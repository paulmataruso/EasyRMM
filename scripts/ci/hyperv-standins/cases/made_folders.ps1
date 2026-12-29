# Cases for a folder a request asks to have made (createFolder: hvlib, and File shares' share_create) and for what an import with a new ID
# leaves of the export it copied (hvlib's Get-ImportStrays, its records and tombstones). Dot-sourced by scripts/ci/test-hyperv-helpers.ps1;
# see harness.ps1 for the case kinds. The export, the import and the share are proven on real Hyper-V by scripts/ci/test-hyperv-transfer.ps1.

$ErrorActionPreference = 'Stop'
$null = Use-HvLib 'ops'

# The files an import copied: the export's own ($Old, and one of its checkpoints), as the request's manifest lists them.
function New-CopiedExport([string]$Root, [string]$Old, [string]$Checkpoint) {
    $files = @()
    foreach ($rel in @("Virtual Machines\$Old.vmcx", "Virtual Machines\$Old.vmgs", "Virtual Machines\$Old.VMRS", "Snapshots\$Checkpoint.vmcx")) {
        $path = Join-Path $Root $rel
        $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path)
        [IO.File]::WriteAllText($path, "copied $rel")
        $files += [pscustomobject]@{ path = $rel; size = [long](Get-Item -LiteralPath $path).Length; sha256 = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant() }
    }
    return $files
}
# A finished import_copy record with a new ID, on the current modeled host.
function New-ImportRecord([string]$NewId, [string]$Root, $Files) {
    $op = [guid]::NewGuid().ToString()
    $steps = @(@{ name = 'realize'; title = 'Register' })
    $params = [pscustomobject]@{ mode = 'newId'; final = $Root; files = @($Files); vmName = 'guest' }
    $r = New-OpJournal $op 'import_copy' 'vm_import' '' '' @('vm') $params $steps 'sha' 'sha' $null 'Nothing.'
    Check 'the record was made' $r.created $true
    $e = $r.entry
    $null = Add-OpOutput $e 'vm' $NewId 0 $false $null
    $null = Add-OpOutput $e 'folder' $Root 0 $false $null
    Set-Prop $e 'state' 'succeeded'
    Set-Prop $e 'endedAt' (Get-NowText)
    $null = Save-OpEntry $e $false
    return $e
}

Case 'an import with a new ID: the copied files of the exported ID are found and deleted, nothing else is' 'standin' {
    Hyper-V\Reset-StandInHosts
    try {
        Use-HvModelHost 'A'
        $dir = New-HvFolder 'imp'
        $vm = Hyper-V\New-VM -Name (New-HvName 'imp') -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path $dir
        $new = ([string]$vm.Id).ToLowerInvariant()
        $root = New-HvFolder 'imp-final'
        $old = [guid]::NewGuid().ToString().ToUpperInvariant()
        $ck = [guid]::NewGuid().ToString().ToUpperInvariant()
        $files = @(New-CopiedExport $root $old $ck)
        $own = Join-Path $root ('Virtual Machines\' + $new + '.vmcx')
        $other = Join-Path $root ('Virtual Machines\' + [guid]::NewGuid().ToString() + '.vmcx')
        [IO.File]::WriteAllText($own, 'the new machine')
        [IO.File]::WriteAllText($other, 'not copied by the import')
        $e = New-ImportRecord $new $root $files
        $copy = Get-ImportedCopy $e
        Check 'the record keeps the new ID' $copy.vmId $new
        Check 'the four copied files are nobody''s' @(Get-ImportStrays $copy).Count 4
        Check 'the finished import is remembered' @(Get-ImportedCopies | Where-Object { $_.opId -eq [string]$e.opId }).Count 1

        # A file that is no longer what was copied stays: the same size, other bytes.
        $rs = Join-Path $root "Virtual Machines\$old.VMRS"
        $was = [IO.File]::ReadAllText($rs)
        [IO.File]::WriteAllText($rs, ('x' * $was.Length))
        Check 'a changed file is kept' @(Get-ImportStrays $copy).Count 3
        [IO.File]::WriteAllText($rs, $was)

        # The tombstone of the old record keeps the list and the new ID.
        $t = New-OpTombstone $e
        Check 'the tombstone names the machine' $t.importedVmId $new
        Check 'and what was copied' @($t.imported.files).Count 4

        Check 'one asked for by its number' @(Remove-ImportStrays $copy 1).Count 1
        Check-True 'only that one went' (-not (Test-Path -LiteralPath (Join-Path $root "Virtual Machines\$old.vmgs")) -and (Test-Path -LiteralPath $rs))
        Check 'then the rest' @(Remove-ImportStrays $copy).Count 3
        Check 'nothing is left of the export' @(Get-ImportStrays $copy).Count 0
        Check-True 'the new machine''s file and the other stay' ((Test-Path -LiteralPath $own) -and (Test-Path -LiteralPath $other))
    } finally {
        Remove-HvModelHosts
        Hyper-V\Reset-StandInHosts
    }
}

Case 'nothing of a copy is taken while another machine uses the folder' 'standin' {
    Hyper-V\Reset-StandInHosts
    try {
        Use-HvModelHost 'A'
        $root = New-HvFolder 'imp-used'
        $old = [guid]::NewGuid().ToString()
        $files = @(New-CopiedExport $root $old ([guid]::NewGuid().ToString()))
        $null = Hyper-V\New-VM -Name (New-HvName 'other') -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path $root
        $copy = [pscustomobject]@{ vmId = [guid]::NewGuid().ToString(); name = 'guest'; root = $root; files = $files }
        Check 'another machine is registered there' @(Get-ImportStrays $copy).Count 0
        Check 'and nothing is deleted' @(Remove-ImportStrays $copy).Count 0
    } finally {
        Remove-HvModelHosts
        Hyper-V\Reset-StandInHosts
    }
}

Case 'a folder is made only outside the system folders, level by level, never over a file or through a link' 'standin' {
    $base = New-HvFolder 'mk'
    $sys = $env:SystemDrive
    foreach ($bad in @("$sys\Windows\x", "$sys\Program Files\x", "$sys\Program Files (x86)\x", "$sys\ProgramData\x", "$sys\ProgramData\EasyRMM\x", "$sys\", "$sys\PROGRA~1\x", "$sys\a. \b", '\\server\share\x')) {
        Check-True "refused: $bad" ((Get-NewFolderReason $bad) -ne '')
    }
    Check 'a new folder is allowed' (Get-NewFolderReason (Join-Path $base 'a\b')) ''
    [IO.File]::WriteAllText((Join-Path $base 'file'), 'x')
    Check 'a file in the way' (Get-Stop { Assert-NewFolder (Join-Path $base 'file\b') }).code 'path_refused'
    $null = New-Item -ItemType Directory -Path (Join-Path $base 'target')
    $null = cmd.exe /c mklink /J (Join-Path $base 'link') (Join-Path $base 'target')
    try {
        Check 'through a link' (Get-Stop { Assert-NewFolder (Join-Path $base 'link\b') }).code 'path_refused'
    } finally { [IO.Directory]::Delete((Join-Path $base 'link'), $false) }
}

Case 'a made folder is written down, and goes again only while it is empty' 'standin' {
    try {
        Use-HvModelHost 'A'
        $base = New-HvFolder 'mk-j'
        $deep = Join-Path $base 'a\b'
        $r = New-OpJournal ([guid]::NewGuid().ToString()) 'write' 'vm_export' '' '' @('export') ([pscustomobject]@{ path = $deep }) @(@{ name = 'job'; title = 'Export' }) 'sha' 'sha' $null 'Nothing.'
        $e = $r.entry
        New-RequestedFolder $e $deep 0
        Check-True 'made' (Test-Path -LiteralPath $deep -PathType Container)
        Check 'both levels, the highest first' @($e.outputs | Where-Object { $_.kind -eq 'madeFolder' } | ForEach-Object { [string]$_.value }) @((Join-Path $base 'a'), $deep)
        New-RequestedFolder $e $deep 0
        Check 'asking again adds nothing' @($e.outputs).Count 2
        [IO.File]::WriteAllText((Join-Path $base 'a\keep.txt'), 'x')
        Remove-MadeFolders $e
        Check-True 'the empty one went' (-not (Test-Path -LiteralPath $deep))
        Check-True 'the one that holds a file stays' (Test-Path -LiteralPath (Join-Path $base 'a'))
    } finally { Remove-HvModelHosts }
}

Case 'share_create makes only the missing levels, never in a system folder, and takes them away again' 'pure' {
    $common = Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)))) 'server/internal/winmod/fileshares/scripts/_common.ps1'
    # The library's own functions, in this case's scope only: it has a Stop-Result that ends the script.
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($common, [ref]$null, [ref]$null)
    foreach ($d in @($ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] -and @('Get-MissingShareLevels', 'Test-LinkFolder', 'Remove-MadeShareFolders', 'Test-PathUnder') -contains $_.Name })) { . ([scriptblock]::Create($d.Extent.Text)) }
    function Stop-Result($code, $message) { throw "stop:$code" }
    $base = New-HvFolder 'share-mk'
    $levels = @(Get-MissingShareLevels (Join-Path $base 'a\b'))
    Check 'the missing levels' $levels @((Join-Path $base 'a'), (Join-Path $base 'a\b'))
    Check 'an existing folder needs none' @(Get-MissingShareLevels $base).Count 0
    foreach ($bad in @("$($env:SystemDrive)\Windows\hvci-x", "$($env:SystemDrive)\ProgramData\hvci-x")) {
        $why = ''
        try { $null = Get-MissingShareLevels $bad } catch { $why = $_.Exception.Message }
        Check "refused: $bad" $why 'stop:protected_path'
    }
    foreach ($l in $levels) { $null = [IO.Directory]::CreateDirectory($l) }
    Remove-MadeShareFolders $levels
    Check-True 'taken away again' (-not (Test-Path -LiteralPath (Join-Path $base 'a')))
}

Case 'a leftover folder that nests empty folders, as a failed export''s staging folder does, is removed whole' 'standin' {
    try {
        Use-HvModelHost 'A'
        $stage = New-HvFolder 'nest'
        $null = New-Item -ItemType Directory -Force -Path (Join-Path $stage 'a1\guest')
        Check 'removed' (Remove-FolderTree $stage @()) ''
        Check-True 'gone' (-not (Test-Path -LiteralPath $stage))
    } finally { Remove-HvModelHosts }
}
