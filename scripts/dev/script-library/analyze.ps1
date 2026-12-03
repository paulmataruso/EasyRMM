# Checks the built-in library's PowerShell scripts with PSScriptAnalyzer, for Windows PowerShell 5.1.
# Run by analyze.sh inside a container that has PowerShell and the PSScriptAnalyzer module; /library is the library's
# windows folder (or one category of it).
param(
    [string]$Path = '/library'
)

$ErrorActionPreference = 'Stop'
$settings = @{
    Severity     = @('Error', 'Warning')
    ExcludeRules = @(
        # The library's scripts report with Write-Output on purpose, and are single files without a module's manifest.
        'PSAvoidUsingWriteHost',
        'PSUseShouldProcessForStateChangingFunctions',
        'PSUseSingularNouns',
        # A script's parameters are what the Run dialog's arguments are; an unused one is caught by the Go tests.
        'PSReviewUnusedParameter',
        # Files are plain ASCII without a byte order mark, by the library's own rule.
        'PSUseBOMForUnicodeEncodedFile'
    )
    Rules        = @{
        PSUseCompatibleSyntax = @{
            Enable         = $true
            TargetVersions = @('5.1')
        }
    }
}

$files = @(Get-ChildItem -Path $Path -Recurse -Filter '*.ps1' | Sort-Object -Property FullName)
$problems = 0
foreach ($file in $files) {
    # A syntax error is reported by the parser itself, with the place.
    $tokens = $null
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
    foreach ($e in @($errors)) {
        $problems++
        Write-Output ('{0}:{1}: SYNTAX {2}' -f $file.FullName.Substring($Path.Length).TrimStart('/'), $e.Extent.StartLineNumber, $e.Message)
    }
    foreach ($r in @(Invoke-ScriptAnalyzer -Path $file.FullName -Settings $settings)) {
        $problems++
        Write-Output ('{0}:{1}: {2} {3}: {4}' -f $file.FullName.Substring($Path.Length).TrimStart('/'), $r.Line, $r.Severity, $r.RuleName, $r.Message)
    }
}
Write-Output ('{0} scripts checked, {1} findings.' -f $files.Count, $problems)
if ($problems -gt 0) { exit 1 }
exit 0
