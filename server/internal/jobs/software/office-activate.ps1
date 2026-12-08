# ---- KMS activation of the volume (LTSC) products (ADR-0105) ------------------------
# Joined into office.ps1 in front of its closing call (software_office.go), like
# office-manage.ps1: it shares the ospp helpers, the product table and Say. The
# GVLK table is office.GVLKs in Go, repeated here; a test keeps the two equal.

# Generic Volume License Keys (Microsoft Learn, "GVLKs for KMS and Active
# Directory-based activation of Office, Project, and Visio"). Office LTSC says it
# installs one by default, but the rc.31 proof and the runner both found none
# after the install, so a KMS install names the key in the Product element
# (Learn, "Deploy Office LTSC 2024": PIDKEY = the GVLK for KMS activation).
$script:Gvlk = @{
    'ProPlus2024Volume' = 'XJ2XN-FW8RK-P4HMP-DKDBV-GCVGB'; 'Standard2024Volume' = 'V28N4-JG22K-W66P8-VTMGK-H6HGR'
    'VisioPro2024Volume' = 'B7TN8-FJ8V3-7QYCP-HQPMV-YY89G'; 'VisioStd2024Volume' = 'JMMVY-XFNQC-KK4HK-9H7R3-WQQTV'
    'ProjectPro2024Volume' = 'FQQ23-N4YCY-73HQ3-FM9WC-76HF4'; 'ProjectStd2024Volume' = 'PD3TT-NTHQQ-VC7CY-MFXK3-G87F8'
    'ProPlus2021Volume' = 'FXYTK-NJJ8C-GB6DW-3DYQT-6F7TH'; 'Standard2021Volume' = 'KDX7X-BNVR8-TXXGX-4Q7Y8-78VT3'
    'VisioPro2021Volume' = 'KNH8D-FGHT4-T8RK3-CTDYJ-K2HT4'; 'VisioStd2021Volume' = 'MJVNY-BYWPY-CWV6J-2RKRT-4M8QG'
    'ProjectPro2021Volume' = 'FTNWT-C6WBT-8HMGF-K9PRX-QV9H8'; 'ProjectStd2021Volume' = 'J2JDC-NJCYY-9RGQ4-YXWMH-T3D4T'
}
# Read-OsppActResult reads what `ospp.vbs /act` printed: Ok when it says the
# activation succeeded, else the first ERROR CODE (0x...) with ospp's own words.
function Read-OsppActResult([string]$Text) {
    $ok = "$Text" -match 'Product activation successful'
    $code = ''
    $desc = ''
    if (-not $ok) {
        if ("$Text" -match 'ERROR CODE:\s*(0x[0-9A-Fa-f]{8})') { $code = $Matches[1].ToUpper().Replace('0X', '0x') }
        if ("$Text" -match 'ERROR DESCRIPTION:\s*(.+)') { $desc = $Matches[1].Trim() }
    }
    return @{ Ok = $ok; Code = $code; Description = $desc }
}

# Get-KmsErrorText turns the error code of `ospp.vbs /act` into one plain
# sentence. Only codes whose meaning Microsoft documents are named (Learn,
# "Troubleshoot KMS activation" / the Software Licensing error list); any other
# code is quoted with ospp's own description, never guessed at.
function Get-KmsErrorText([string]$Code, [string]$Description) {
    switch ($Code.ToUpper()) {
        '0XC004F038' { return 'the KMS host has not yet counted enough computers (it needs at least 5 Office computers, 25 for some editions, asking it).' }
        '0XC004F074' { return 'no KMS host could be reached, so check the host name, the port and the network.' }
        '0X8007232B' { return 'the KMS host name was not found in DNS.' }
        '0X8007232A' { return 'the DNS server failed while looking up the KMS host.' }
        '0XC004F041' { return 'the KMS host has not been activated by Microsoft yet.' }
        '0XC004F042' { return 'this KMS host cannot activate this Office edition (its key does not cover it).' }
        '0XC004F039' { return 'the KMS host is not enabled.' }
        '0XC004F050' { return 'the product key is not valid for this Office.' }
        '0X80072EE2' { return 'the KMS host did not answer in time.' }
        '0X80072EFD' { return 'a connection to the KMS host could not be made.' }
    }
    if ($Code) { return "activation failed with error $Code$(if ($Description) { ': ' + $Description } else { '' })." }
    return 'activation failed and ospp.vbs gave no error code.'
}

# Invoke-OfficeActivation does the KMS part for the requested volume products:
# the GVLK is installed when no Office key is present (never over a key that
# is there, which could be a MAK), the KMS host and port are written and read
# back, `ospp.vbs /act` runs, and the result is judged by its error code.
# Returns @{ Licensed; Text; OsppText }; Text is the plain reason when not licensed.
function Invoke-OfficeActivation($r) {
    $ospp = Find-Ospp
    if (-not $ospp) { return @{ Licensed = $false; Text = 'ospp.vbs was not found in the Office folder.'; OsppText = '' } }
    $before = Read-OsppStatus (Invoke-Ospp $ospp @('/dstatus'))
    if (@($before.Blocks).Count -eq 0) {
        foreach ($p in $r.Products) {
            if ($script:Gvlk.ContainsKey($p)) {
                Say "Installing the generic volume key for $p."
                $null = Invoke-Ospp $ospp @("/inpkey:$($script:Gvlk[$p])")
            }
        }
    }
    if ($r.KmsHost) {
        $null = Invoke-Ospp $ospp @("/sethst:$($r.KmsHost)")
        if ($r.KmsPort) { $null = Invoke-Ospp $ospp @("/setprt:$($r.KmsPort)") }
    } else { $null = Invoke-Ospp $ospp @('/remhst') }
    $actText = Invoke-Ospp $ospp @('/act')
    $osppText = Invoke-Ospp $ospp @('/dstatus')
    $st = Read-OsppStatus $osppText
    $act = Read-OsppActResult $actText
    Say "ospp.vbs /act: $(if ($act.Ok) { 'activated' } elseif ($act.Code) { "error $($act.Code)" } else { 'no result' }); KMS host written: $($st.Kms)."
    if ($st.Licensed) { return @{ Licensed = $true; Text = ''; OsppText = $osppText } }
    if (@($st.Blocks).Count -eq 0) { return @{ Licensed = $false; Text = 'no product key is installed, so Office cannot be activated.'; OsppText = $osppText } }
    if (-not $act.Code -and "$actText" -match 'did not finish in two minutes') { return @{ Licensed = $false; Text = 'the activation request got no answer in two minutes.'; OsppText = $osppText } }
    return @{ Licensed = $false; Text = (Get-KmsErrorText $act.Code $act.Description); OsppText = $osppText }
}
