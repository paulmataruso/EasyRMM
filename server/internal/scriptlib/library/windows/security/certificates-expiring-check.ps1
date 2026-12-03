<#
.SYNOPSIS
Lists the computer's own certificates and fails when one has expired or expires within the given days.

.DESCRIPTION
EasyRMM built-in script win.security.certificates-expiring-check. Read-only. Of a private key it only says whether
the certificate has one.
Exit code 0: no certificate has expired or expires within the days given. Exit code 1: at least one does.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(0, 3650)]
    [int]$Days = 30
)

$ErrorActionPreference = 'Stop'

$maxRows = 200

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Limit-Text {
    param([string]$Text, [int]$Length)
    if ($Text.Length -le $Length) { return $Text }
    $Text.Substring(0, $Length - 3) + '...'
}

# The computer's own certificate stores: the name Windows shows, and the store's name in the system.
$stores = @(
    @{ Label = 'Personal'; Name = 'My' }
    @{ Label = 'Web Hosting'; Name = 'WebHosting' }
    @{ Label = 'Remote Desktop'; Name = 'Remote Desktop' }
)

# What a certificate may be used for, by the purpose's number: its name on the computer follows the language.
$purposes = @{
    '1.3.6.1.5.5.7.3.1'      = 'server authentication'
    '1.3.6.1.5.5.7.3.2'      = 'client authentication'
    '1.3.6.1.5.5.7.3.3'      = 'code signing'
    '1.3.6.1.5.5.7.3.4'      = 'secure email'
    '1.3.6.1.5.5.7.3.8'      = 'time stamping'
    '1.3.6.1.5.5.7.3.9'      = 'OCSP signing'
    '1.3.6.1.5.2.3.5'        = 'KDC authentication'
    '1.3.6.1.5.5.8.2.2'      = 'IPsec'
    '1.3.6.1.4.1.311.10.3.4' = 'file encryption'
    '1.3.6.1.4.1.311.10.3.12' = 'document signing'
    '1.3.6.1.4.1.311.20.2.1' = 'enrollment agent'
    '1.3.6.1.4.1.311.20.2.2' = 'smart card sign-in'
    '1.3.6.1.4.1.311.54.1.2' = 'Remote Desktop'
    '1.3.6.1.4.1.311.80.1'   = 'document encryption'
    '2.5.29.37.0'            = 'any'
}

$now = Get-Date
$simple = [System.Security.Cryptography.X509Certificates.X509NameType]::SimpleName
$found = New-Object System.Collections.Generic.List[object]
foreach ($store in $stores) {
    $path = 'Cert:\LocalMachine\{0}' -f $store.Name
    if (-not (Test-Path -LiteralPath $path)) { continue }
    foreach ($certificate in @(Get-ChildItem -LiteralPath $path -ErrorAction SilentlyContinue)) {
        $usage = @($certificate.Extensions | Where-Object { $_ -is [System.Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension] } |
                ForEach-Object { $_.EnhancedKeyUsages } | ForEach-Object { if ($purposes.ContainsKey($_.Value)) { $purposes[$_.Value] } else { $_.Value } })
        $selfSigned = $certificate.Subject -eq $certificate.Issuer
        $daysLeft = [int][math]::Floor(($certificate.NotAfter - $now).TotalDays)
        # The self-signed certificate of Remote Desktop is made, and made anew when it runs out, by Windows itself.
        $renewedByWindows = $store.Name -eq 'Remote Desktop' -and $selfSigned
        $state = if ($certificate.NotAfter -lt $now) {
            'EXPIRED'
        } elseif ($daysLeft -lt $Days) {
            'EXPIRES SOON'
        } elseif ($certificate.NotBefore -gt $now) {
            'not valid yet'
        } else {
            'ok'
        }
        $found.Add([pscustomobject]@{
                Store       = $store.Label
                Subject     = $certificate.GetNameInfo($simple, $false)
                Issuer      = if ($selfSigned) { '(self-signed)' } else { $certificate.GetNameInfo($simple, $true) }
                NotAfter    = $certificate.NotAfter
                DaysLeft    = $daysLeft
                HasKey      = [bool]$certificate.HasPrivateKey
                Purposes    = if ($usage.Count -gt 0) { $usage -join ', ' } else { 'all' }
                Thumbprint  = $certificate.Thumbprint
                State       = $state
                Finding     = ($state -eq 'EXPIRED' -or $state -eq 'EXPIRES SOON') -and -not $renewedByWindows
                AutoRenewed = $renewedByWindows
            })
    }
}

if ($found.Count -eq 0) {
    Write-Output 'Result: the computer has no certificate of its own (stores Personal, Web Hosting and Remote Desktop are empty).'
    exit 0
}

$sorted = @($found | Sort-Object -Property NotAfter)
Write-Output '== Certificates of this computer, the first to expire first =='
Write-Table @($sorted | Select-Object -First $maxRows | ForEach-Object {
        [pscustomobject]@{
            Store         = $_.Store
            Subject       = Limit-Text $_.Subject 40
            Issuer        = Limit-Text $_.Issuer 32
            'Valid until' = $_.NotAfter.ToString('yyyy-MM-dd')
            'Days left'   = $_.DaysLeft
            'Private key' = if ($_.HasKey) { 'yes' } else { 'no' }
            Purposes      = Limit-Text $_.Purposes 44
            Thumbprint    = $_.Thumbprint
            State         = if ($_.AutoRenewed -and $_.State -ne 'ok') { $_.State.ToLower() + ' (Windows renews it)' } else { $_.State }
        }
    })
if ($sorted.Count -gt $maxRows) { Write-Output ('... and {0} more that expire later.' -f ($sorted.Count - $maxRows)) }
Write-Output ''

$expired = @($sorted | Where-Object { $_.Finding -and $_.State -eq 'EXPIRED' })
$soon = @($sorted | Where-Object { $_.Finding -and $_.State -eq 'EXPIRES SOON' })
$total = if ($sorted.Count -eq 1) { '1 certificate' } else { '{0} certificates' -f $sorted.Count }
if ($expired.Count -gt 0 -or $soon.Count -gt 0) {
    $named = @(@($expired) + @($soon) | Select-Object -First 5 | ForEach-Object { '{0} ({1})' -f (Limit-Text $_.Subject 40), $_.NotAfter.ToString('yyyy-MM-dd') }) -join ', '
    $more = if (($expired.Count + $soon.Count) -gt 5) { ', and {0} more' -f ($expired.Count + $soon.Count - 5) } else { '' }
    $parts = @()
    if ($expired.Count -eq 1) { $parts += '1 has expired' } elseif ($expired.Count -gt 1) { $parts += '{0} have expired' -f $expired.Count }
    if ($soon.Count -eq 1) { $parts += '1 expires within {0} days' -f $Days } elseif ($soon.Count -gt 1) { $parts += '{0} expire within {1} days' -f $soon.Count, $Days }
    Write-Output ('Result: of {0}, {1}: {2}{3}.' -f $total, ($parts -join ' and '), $named, $more)
    exit 1
}
$next = $sorted | Where-Object { -not $_.AutoRenewed } | Select-Object -First 1
if ($null -eq $next) {
    Write-Output ('Result: {0}, made by Windows for Remote Desktop and renewed by Windows itself; nothing here needs a hand.' -f $total)
} else {
    Write-Output ('Result: none of {0} expires within {1} days; the next is {2} on {3}.' -f $total, $Days, (Limit-Text $next.Subject 40), $next.NotAfter.ToString('yyyy-MM-dd'))
}
exit 0
