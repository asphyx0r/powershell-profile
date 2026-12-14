#requires -Version 7.2.11
<#
.SYNOPSIS
    Vérifie le statut du profil depuis un des trois contextes Windows réels.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Standard', 'FilteredAdmin', 'ElevatedAdmin')]
    [string] $Context
)

$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { throw 'Windows is required.' }
if ('PowerShellProfile.ShellAdminStatus' -as [type]) {
    throw 'Start a fresh pwsh -NoProfile process to measure this revision.'
}
$root = Split-Path -Parent $PSScriptRoot
$file = 'Microsoft.PowerShell_profile.ps1'
$revision = git -C $root rev-parse HEAD
if ($LASTEXITCODE -ne 0) { throw 'Cannot identify the revision.' }
git -C $root diff --quiet HEAD -- $file
if ($LASTEXITCODE -ne 0) { throw 'The tested profile must match HEAD.' }

# whoami includes deny-only groups. IsInRole checks the enabled group in this token.
$rows = & (Join-Path $env:SystemRoot 'System32/whoami.exe') /groups /fo csv /nh
if ($LASTEXITCODE -ne 0) { throw 'Cannot identify token groups.' }
$groups = $rows | ConvertFrom-Csv -Header Name, Type, SID, Attributes
if (-not ($groups.SID -match '^S-1-')) { throw 'Unexpected whoami group output.' }
$member = $groups.SID -contains 'S-1-5-32-544'
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
try {
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    $enabled = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}
finally { $identity.Dispose() }

# Charger la seule fonction mesurée sans le profil personnel ni le workspace PSMux.
$tokens = $null
$parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root $file), [ref] $tokens, [ref] $parseErrors)
if ($parseErrors.Count) { throw 'The tested profile contains syntax errors.' }
$command = $ast.Find({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-ShellAdminStatus'
}, $false)
if (-not $command) { throw 'Missing Get-ShellAdminStatus.' }
. ([scriptblock]::Create($command.Extent.Text))
$status = Get-ShellAdminStatus
$verified = $member -eq ($Context -ne 'Standard') -and $enabled -eq ($Context -eq 'ElevatedAdmin') -and
    $status.AccountAdmin -eq $member -and $status.IsShellElevated -eq $enabled
[pscustomobject]@{
    Commit = $revision
    PowerShell = $PSVersionTable.PSVersion.ToString()
    Context = $Context
    AdminGroupPresent = $member
    AdminRoleEnabled = $enabled
    AccountAdmin = $status.AccountAdmin
    IsShellElevated = $status.IsShellElevated
    Success = $verified
} | ConvertTo-Json
if (-not $verified) { throw 'Unexpected Windows context or profile status.' }
