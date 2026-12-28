Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$version = 1
#@library common
$made = @()
try {
    Assert-Smb
    $name = [string]$p.name
    Assert-Unprotected $name
    if ($null -ne (Get-SmbShare -Name $name -ErrorAction SilentlyContinue)) { Stop-Result 'exists' 'A share of this name already exists.' }
    $make = ((Get-Prop $p 'createFolder') -eq $true)
    $path = Assert-ShareablePath ([string]$p.path) $make
    $enum = [string](Get-Prop $p 'enumeration')
    if ($enum -eq '') { $enum = 'AccessBased' }
    $cache = [string](Get-Prop $p 'caching')
    if ($cache -eq '') { $cache = 'Manual' }
    $desc = [string](Get-Prop $p 'description')
    if ($make) {
        foreach ($level in @(Get-MissingShareLevels $path)) {
            $null = [System.IO.Directory]::CreateDirectory($level)
            $made += $level
        }
    }
    New-SmbShare -Name $name -Path $path -Description $desc -FolderEnumerationMode $enum -CachingMode $cache -ReadAccess 'BUILTIN\Administrators' | Out-Null
    Write-Result $true ([ordered]@{ done = $true; madeFolder = @($made) }) $null $null
} catch {
    Remove-MadeShareFolders $made
    Write-Result $false $null 'command_failed' ('Creating the share failed: ' + $_.Exception.GetType().Name)
}
