#requires -Version 7.4
[CmdletBinding()]
param([Parameter(Mandatory)] [string] $PathList)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$settings = Join-Path $root 'tools/ProfileValidationAnalyzerSettings.psd1'
$versions = Import-PowerShellDataFile -LiteralPath (Join-Path $root 'tools/ProfileValidationModuleVersions.psd1')
Import-Module -Name PSScriptAnalyzer -RequiredVersion $versions.PSScriptAnalyzer
$formatSettings = @{
    IncludeRules = @('PSUseConsistentWhitespace')
    Rules = @{
        PSUseConsistentWhitespace = @{
            Enable = $true
            CheckOperator = $true
            CheckPipe = $true
            IgnoreAssignmentOperatorInsideHashTable = $true
        }
    }
}

$files = [IO.File]::ReadAllText($PathList).Split([char] 0, [StringSplitOptions]::RemoveEmptyEntries)
foreach ($file in $files) {
    $path = Join-Path $root $file
    $tokens = $null
    $parseErrors = $null
    $null = [Management.Automation.Language.Parser]::ParseFile($path, [ref] $tokens, [ref] $parseErrors)
    foreach ($errorFound in $parseErrors) {
        throw "${file}:$($errorFound.Extent.StartLineNumber): $($errorFound.Message)"
    }

    $analyzerPath = [WildcardPattern]::Escape($path)
    $diagnostics = @(Invoke-ScriptAnalyzer -Path $analyzerPath -Settings $settings |
        Where-Object { $_.Severity -in 'ParseError', 'Error', 'Warning' })
    $changedLines = [Collections.Generic.HashSet[int]]::new()
    foreach ($hunk in [IO.File]::ReadLines("$path.hunks")) {
        $start, $count = $hunk.Split(',')
        if ($null -eq $count) { $count = 1 }
        for ($number = [int] $start; $number -lt [int] $start + [int] $count; $number++) {
            $null = $changedLines.Add($number)
        }
    }
    $diagnostics += @(Invoke-ScriptAnalyzer -Path $analyzerPath -Settings $formatSettings |
        Where-Object { $changedLines.Contains($_.Line) })
    foreach ($diagnostic in $diagnostics) {
        [Console]::Error.WriteLine("${file}:$($diagnostic.Line) $($diagnostic.RuleName): $($diagnostic.Message)")
    }
    if ($diagnostics.Count -gt 0) { exit 1 }
}
