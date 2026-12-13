#requires -Version 7.2.11
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$versions = Import-PowerShellDataFile -LiteralPath (Join-Path $root 'tools/ProfileValidationModuleVersions.psd1')
Import-Module -Name Pester -RequiredVersion $versions.Pester

$configuration = New-PesterConfiguration
$configuration.TestRegistry.Enabled = $false
$configuration.Run.Path = Join-Path $root 'tests'
$configuration.Run.PassThru = $true
$configuration.Filter.Tag = 'PrePush'
$result = Invoke-Pester -Configuration $configuration
if ($null -eq $result -or $result.Result -ne 'Passed' -or $result.PassedCount -lt 1 -or
    $result.SkippedCount -gt 0 -or $result.InconclusiveCount -gt 0 -or
    @($result.NotRun | Where-Object ShouldRun).Count -gt 0) {
    throw 'The PrePush tests must run and pass on the pushed revision.'
}
