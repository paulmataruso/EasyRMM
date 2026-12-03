<#
.SYNOPSIS
Lists what Microsoft Defender is told not to scan: excluded paths, extensions, processes and addresses.

.DESCRIPTION
EasyRMM built-in script win.security.defender-exclusions. Read-only.
Exit code 0 always, unless Windows cannot be asked at all.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$maxPerKind = 100

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

$service = Get-CimInstance -ClassName Win32_Service -Filter "Name = 'WinDefend'"
if ($null -eq $service -or -not (Get-Command -Name Get-MpPreference -ErrorAction SilentlyContinue)) {
    Write-Output 'Result: Microsoft Defender is not installed on this computer; it has no exclusions to list.'
    exit 0
}

$preference = $null
try {
    $preference = Get-MpPreference -ErrorAction Stop
} catch {
    # Defender's service is stopped where another product is the antivirus.
    Write-Output ('Result: Microsoft Defender does not answer (its service is {0}), so its exclusions cannot be listed. Windows says: {1}' -f $service.State.ToLower(), $_.Exception.Message.Trim())
    exit 0
}

# The kinds of exclusion, in the order they are listed, with the setting that holds each.
$kinds = @(
    @{ Kind = 'Path'; Property = 'ExclusionPath'; Counted = 'excluded paths' }
    @{ Kind = 'Extension'; Property = 'ExclusionExtension'; Counted = 'excluded extensions' }
    @{ Kind = 'Process'; Property = 'ExclusionProcess'; Counted = 'excluded processes' }
    @{ Kind = 'Address'; Property = 'ExclusionIpAddress'; Counted = 'excluded addresses' }
    @{ Kind = 'Attack surface reduction'; Property = 'AttackSurfaceReductionOnlyExclusions'; Counted = 'excluded from attack surface reduction' }
    @{ Kind = 'Controlled folder access, allowed program'; Property = 'ControlledFolderAccessAllowedApplications'; Counted = 'programs allowed through controlled folder access' }
)

$rows = New-Object System.Collections.Generic.List[object]
$counts = @()
$hidden = $false
$total = 0
foreach ($kind in $kinds) {
    $property = $preference.PSObject.Properties[$kind.Property]
    $values = @()
    if ($null -ne $property) { $values = @($property.Value | Where-Object { $_ } | ForEach-Object { [string]$_ } | Sort-Object) }
    # Where a policy hides the exclusions, Defender answers with a sentence that starts "N/A:" in place of the list.
    if ($values.Count -gt 0 -and $values[0] -like 'N/A:*') {
        $hidden = $true
        $rows.Add([pscustomobject]@{ Kind = $kind.Kind; Excluded = 'hidden by a policy of this computer' })
        continue
    }
    if ($values.Count -eq 0) {
        $rows.Add([pscustomobject]@{ Kind = $kind.Kind; Excluded = 'none' })
        continue
    }
    $total += $values.Count
    $counts += '{0} {1}' -f $values.Count, $kind.Counted
    foreach ($value in @($values | Select-Object -First $maxPerKind)) {
        $rows.Add([pscustomobject]@{ Kind = $kind.Kind; Excluded = $value })
    }
    if ($values.Count -gt $maxPerKind) {
        $rows.Add([pscustomobject]@{ Kind = $kind.Kind; Excluded = '... and {0} more' -f ($values.Count - $maxPerKind) })
    }
}

Write-Output '== Microsoft Defender exclusions =='
Write-Table $rows
Write-Output ''

$os = Get-CimInstance -ClassName Win32_OperatingSystem
if ($os.ProductType -ne 1) {
    Write-Output 'On Windows Server, Defender also leaves out the files of the installed server roles by itself; those are not listed here.'
    Write-Output ''
}

if ($hidden) {
    Write-Output ('Result: a policy hides Microsoft Defender''s exclusions on this computer; {0} entries could be read.' -f $total)
} elseif ($total -eq 0) {
    Write-Output 'Result: Microsoft Defender has no exclusions.'
} else {
    Write-Output ('Result: Microsoft Defender has {0} entries: {1}.' -f $total, ($counts -join ', '))
}
exit 0
