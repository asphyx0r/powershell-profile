#requires -Version 7.2.11
<#
.SYNOPSIS
    Valide le profil, son installateur et le script d'initialisation PSMux avec Parser, PSScriptAnalyzer et Pester.
.DESCRIPTION
    À exécuter dans un processus pwsh -NoProfile séparé. N'installe aucun module.
    Le profil local personnel n'est JAMAIS exécuté par cette suite : son analyse
    syntaxique et statique peut être demandée avec -IncludeLocal.
    Les opérations WinGet et d'arrêt sont simulées dans les tests. Les sondes
    d'arguments et l'essai de déploiement écrivent uniquement dans TestDrive.
    Les diagnostics d'erreur/avertissement et les tests ignorés/non exécutés
    provoquent un échec. Les messages Information seuls ne font pas échouer.
.EXAMPLE
    pwsh -NoProfile -NonInteractive -File .\Test-ProfileQuality.ps1
.EXAMPLE
    pwsh -NoProfile -NonInteractive -File .\Test-ProfileQuality.ps1 -Path $PROFILE.CurrentUserCurrentHost -IncludeLocal
#>
[CmdletBinding()]
param(
    [ValidateNotNullOrEmpty()]
    [string] $Path = (Join-Path (Split-Path -Parent $PSScriptRoot) 'Microsoft.PowerShell_profile.ps1'),
    [ValidateNotNullOrEmpty()]
    [string] $PsmuxInitPath = (Join-Path $PSScriptRoot 'Initialize-PsmuxWorkspace.ps1'),
    [switch] $IncludeLocal,
    [ValidateNotNullOrEmpty()]
    [string] $ReportDirectory = (Join-Path $PSScriptRoot 'reports')
)

$ErrorActionPreference = 'Stop'
$resolvedProfile = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).ProviderPath
if (-not (Test-Path -LiteralPath $resolvedProfile -PathType Leaf)) { throw "Profil introuvable : '$Path'." }
$resolvedPsmuxInit = (Resolve-Path -LiteralPath $PsmuxInitPath -ErrorAction Stop).ProviderPath
if (-not (Test-Path -LiteralPath $resolvedPsmuxInit -PathType Leaf)) {
    throw "Script d'initialisation PSMux introuvable : '$PsmuxInitPath'."
}
$dependencies = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'ProfileValidationModuleVersions.psd1')
foreach ($name in @('PSScriptAnalyzer', 'Pester')) {
    $version = [version] $dependencies[$name]
    if (-not (Get-Module -ListAvailable -Name $name | Where-Object Version -EQ $version)) {
        throw "$name $version est requis. Exécutez Install-ProfileValidationToolset.ps1 explicitement."
    }
    Import-Module -Name $name -RequiredVersion $version -ErrorAction Stop
}

$null = New-Item -ItemType Directory -Path $ReportDirectory -Force -ErrorAction Stop
$ReportDirectory = (Resolve-Path -LiteralPath $ReportDirectory).ProviderPath
$projectRoot = Split-Path -Parent $PSScriptRoot
$testDirectory = Join-Path $projectRoot 'tests'
$scriptExtensions = @('.ps1', '.psm1', '.psd1')
if (Test-Path -LiteralPath (Join-Path $projectRoot '.git')) {
    $tracked = git -C $projectRoot -c core.quotepath=false ls-files -z -- '*.ps1' '*.psm1' '*.psd1'
    if ($LASTEXITCODE -ne 0) { throw "Impossible d'inventorier les scripts suivis par Git." }
    $inventory = foreach ($relativePath in ($tracked -split [char]0)) {
        if ($relativePath) { Get-Item -LiteralPath (Join-Path $projectRoot $relativePath) -ErrorAction Stop }
    }
}
else {
    # Un kit exporté conserve le profil à la racine, les outils et les tests.
    $inventory = @(
        Get-ChildItem -LiteralPath $projectRoot -File
        Get-ChildItem -LiteralPath $PSScriptRoot, $testDirectory -File -Recurse
    ) | Where-Object Extension -In $scriptExtensions
}
$testPrefix = $testDirectory + [IO.Path]::DirectorySeparatorChar
$testFiles = @($inventory | Where-Object { $_.FullName.StartsWith($testPrefix) })
$bundledEntries = @(
    (Join-Path $projectRoot 'Microsoft.PowerShell_profile.ps1')
    (Join-Path $PSScriptRoot 'Initialize-PsmuxWorkspace.ps1')
)
$productionFiles = @(
    $resolvedProfile
    $resolvedPsmuxInit
    foreach ($file in $inventory) {
        if ($file.FullName -notin $bundledEntries -and -not $file.FullName.StartsWith($testPrefix) -and
            $file.Name -ne 'Microsoft.PowerShell_profile.local.ps1') { $file.FullName }
    }
) | Sort-Object -Unique
if ($IncludeLocal) {
    $localPath = Join-Path (Split-Path $resolvedProfile -Parent) 'Microsoft.PowerShell_profile.local.ps1'
    if (Test-Path -LiteralPath $localPath -PathType Leaf) { $productionFiles += $localPath }
}
$syntaxFiles = @($productionFiles) + @($testFiles | ForEach-Object FullName)

$syntaxDiagnostics = @(
    foreach ($file in $syntaxFiles) {
        $tokens = $null
        $errorsFound = $null
        [void] [System.Management.Automation.Language.Parser]::ParseFile($file, [ref] $tokens, [ref] $errorsFound)
        foreach ($parseError in $errorsFound) {
            [pscustomobject]@{
                File = $file
                Line = $parseError.Extent.StartLineNumber
                Column = $parseError.Extent.StartColumnNumber
                Message = $parseError.Message
            }
        }
    }
)
ConvertTo-Json -InputObject @($syntaxDiagnostics) -Depth 4 |
    Set-Content -LiteralPath (Join-Path $ReportDirectory 'parser-results.json') -Encoding utf8
if ($syntaxDiagnostics.Count -gt 0) {
    $syntaxDiagnostics | Format-Table -AutoSize | Out-Host
    throw "Échec : $($syntaxDiagnostics.Count) erreur(s) de syntaxe. Pester non exécuté."
}

$analyzerDiagnostics = @(
    foreach ($file in $productionFiles) {
        Invoke-ScriptAnalyzer -Path $file -Settings (Join-Path $PSScriptRoot 'ProfileValidationAnalyzerSettings.psd1') -ErrorAction Stop
    }
)
ConvertTo-Json -InputObject @($analyzerDiagnostics | Select-Object ScriptName, ScriptPath, Line, Column, Severity, RuleName, Message) -Depth 5 |
    Set-Content -LiteralPath (Join-Path $ReportDirectory 'scriptanalyzer-results.json') -Encoding utf8
if ($analyzerDiagnostics.Count -gt 0) {
    $analyzerDiagnostics | Format-Table ScriptName, Line, Severity, RuleName, Message -Wrap | Out-Host
}

$configuration = New-PesterConfiguration
# La suite n'utilise pas le Registre Windows.
$configuration.TestRegistry.Enabled = $false
$configuration.Run.Path = @()
$configuration.Run.Container = @(
    foreach ($testFile in $testFiles | Where-Object Name -Like '*.Tests.ps1') {
        $data = switch ($testFile.Name) {
            'Test-Profile.Tests.ps1' { @{ ProfilePath = $resolvedProfile } }
            'Test-PsmuxInitialization.Tests.ps1' { @{ PsmuxInitPath = $resolvedPsmuxInit } }
            default { @{} }
        }
        New-PesterContainer -Path $testFile.FullName -Data $data
    }
)
$configuration.Run.PassThru = $true
$configuration.Run.Exit = $false
$configuration.Output.Verbosity = 'Detailed'
$configuration.TestResult.Enabled = $true
$configuration.TestResult.OutputFormat = 'NUnitXml'
$configuration.TestResult.OutputPath = Join-Path $ReportDirectory 'pester-results.xml'
$result = Invoke-Pester -Configuration $configuration
if ($null -eq $result) { throw 'Pester n''a retourné aucun résultat exploitable.' }

$blockingDiagnostics = @($analyzerDiagnostics | Where-Object { $_.Severity.ToString() -in @('Error', 'Warning', 'ParseError') })
$success = (
    $null -ne $result -and $result.Result -eq 'Passed' -and $result.TotalCount -gt 0 -and
    $result.FailedCount -eq 0 -and $result.SkippedCount -eq 0 -and $result.NotRunCount -eq 0 -and
    $blockingDiagnostics.Count -eq 0
)
$summary = [pscustomobject]@{
    GeneratedAt = (Get-Date).ToString('o')
    Profile = $resolvedProfile
    SHA256 = (Get-FileHash -LiteralPath $resolvedProfile -Algorithm SHA256).Hash
    PsmuxInit = $resolvedPsmuxInit
    PsmuxInitSHA256 = (Get-FileHash -LiteralPath $resolvedPsmuxInit -Algorithm SHA256).Hash
    PowerShell = $PSVersionTable.PSVersion.ToString()
    Platform = $PSVersionTable.Platform
    Pester = (Get-Module Pester).Version.ToString()
    PSScriptAnalyzer = (Get-Module PSScriptAnalyzer).Version.ToString()
    ParserErrors = $syntaxDiagnostics.Count
    AnalyzedFiles = @($productionFiles)
    AnalyzerBlockingDiagnostics = $blockingDiagnostics.Count
    AnalyzerTotalDiagnostics = $analyzerDiagnostics.Count
    TestsTotal = $result.TotalCount
    TestsPassed = $result.PassedCount
    TestsFailed = $result.FailedCount
    TestsSkipped = $result.SkippedCount
    TestsNotRun = $result.NotRunCount
    Success = $success
    RealWindowsMaintenanceTested = $false
}
$summary | ConvertTo-Json -Depth 4 |
    Set-Content -LiteralPath (Join-Path $ReportDirectory 'quality-summary.json') -Encoding utf8
$summary | Format-List | Out-Host
if (-not $success) { throw 'Validation échouée : consultez les rapports. Ne déployez pas cette version sans examiner les diagnostics.' }
Write-Output 'Parser, PSScriptAnalyzer et Pester : contrôles réussis. Les opérations Windows réelles restent à vérifier séparément.'
