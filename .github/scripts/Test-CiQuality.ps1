#requires -Version 7.4
[CmdletBinding()]
param([Parameter(Mandatory)] [string] $RuntimeVersion)

$ErrorActionPreference = 'Stop'
$reports = Join-Path $env:RUNNER_TEMP 'profile-reports'
$exe = Join-Path $env:RUNNER_TEMP 'pwsh/pwsh.exe'
$parameters = @{}
if ([version] $RuntimeVersion -lt [version] '7.4') {
    $parameters.AnalyzerPowerShellPath = (Get-Process -Id $PID).Path
}
& $exe -NoProfile -NonInteractive -File ./tools/Test-ProfileQuality.ps1 -ReportDirectory $reports @parameters
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
$summary = Get-Content -Raw -LiteralPath (Join-Path $reports 'quality-summary.json') | ConvertFrom-Json
if (-not $summary.Success -or $summary.PowerShell -ne $RuntimeVersion -or $summary.TestsInconclusive -ne 0) {
    throw 'Quality suite did not pass under the requested runtime.'
}
if (-not (Test-Path -LiteralPath (Join-Path $reports 'pester-results.xml') -PathType Leaf)) {
    throw 'Missing Pester report.'
}
