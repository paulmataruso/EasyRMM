Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$version = 1

function Write-Result($ok, $data, $code, $message) {
    $r = [ordered]@{ ok = $ok; version = $version; data = $data; error = $null }
    if (-not $ok) { $r.error = [ordered]@{ code = $code; message = $message } }
    [Console]::Out.WriteLine('EASYRMM-WINMOD-RESULT-V1 ' + (ConvertTo-Json -InputObject $r -Compress -Depth 8))
}
function Get-Prop($o, $name) {
    if ($null -ne $o -and $null -ne $o.PSObject.Properties[$name]) { return $o.$name }
    return $null
}
function Get-Utc($t) {
    if ($null -eq $t) { return $null }
    $d = [datetime]$t
    # AD FS writes 1 January 1900 for "never".
    if ($d.Year -le 1900) { return $null }
    return $d.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
}
function Get-Cut($text, $max) {
    $s = [string]$text
    if ($s.Length -gt $max) { return $s.Substring(0, $max) }
    return $s
}

function Get-Expiry($certs) {
    $dates = @(@($certs) | Where-Object { $null -ne $_ } | ForEach-Object { $_.NotAfter } | Sort-Object)
    if ($dates.Count -eq 0) { return $null }
    return Get-Utc $dates[0]
}

try {
    if (-not (Get-Module -ListAvailable -Name ADFS)) {
        Write-Result $false $null 'module_missing' 'The ADFS PowerShell module is not installed on this computer.'
        exit 0
    }
    Import-Module ADFS
    if ([string](Get-AdfsSyncProperties).Role -eq 'SecondaryComputer') {
        Write-Result $false $null 'secondary_server' 'This is a secondary server. Trusts are read on the primary server.'
        exit 0
    }
    $all = @(Get-AdfsRelyingPartyTrust | Sort-Object Name)
    $relying = @($all | Select-Object -First 200 | ForEach-Object {
            $checked = Get-Utc (Get-Prop $_ 'LastMonitoredTime')
            # The check result says nothing until AD FS has looked at least once.
            $ok = $null
            if ($null -ne $checked) { $ok = [bool](Get-Prop $_ 'LastPublishedPolicyCheckSuccessful') }
            [ordered]@{
                name = Get-Cut $_.Name 200
                enabled = [bool]$_.Enabled
                identifiers = @($_.Identifier | Select-Object -First 10 | ForEach-Object { Get-Cut $_ 300 })
                monitoring = [bool]$_.MonitoringEnabled
                autoUpdate = [bool]$_.AutoUpdateEnabled
                metadataUrl = Get-Cut (Get-Prop $_ 'MetadataUrl') 500
                lastChecked = $checked
                checkSucceeded = $ok
                conflict = [bool](Get-Prop $_ 'ConflictWithPublishedPolicy')
                encryptionExpires = Get-Expiry (Get-Prop $_ 'EncryptionCertificate')
                signingExpires = Get-Expiry (Get-Prop $_ 'RequestSigningCertificate')
            }
        })
    $providers = @(Get-AdfsClaimsProviderTrust | Sort-Object Name | Select-Object -First 200 | ForEach-Object {
            [ordered]@{ name = Get-Cut $_.Name 200; enabled = [bool]$_.Enabled }
        })
    Write-Result $true ([ordered]@{ relyingParties = $relying; claimsProviders = $providers; truncated = ($all.Count -gt 200) }) $null $null
} catch {
    Write-Result $false $null 'command_failed' ('Reading the AD FS trusts failed: ' + $_.Exception.GetType().Name)
}
