#requires -Version 7.2.11
<#
.SYNOPSIS
    Vérifie le statut du profil depuis un des trois contextes Windows réels.
.PARAMETER InstalledProfile
    Copie isolée du profil de travail, identique octet par octet. Sans ce paramètre, exige la version HEAD.
#>
[CmdletBinding(DefaultParameterSetName = 'Commit')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Commit')]
    [Parameter(ParameterSetName = 'Installed')]
    [ValidateSet('Standard', 'FilteredAdmin', 'ElevatedAdmin')]
    [string] $Context,
    [Parameter(Mandatory, ParameterSetName = 'Installed')]
    [string] $InstalledProfile
)

$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { throw 'Windows is required.' }
if ('PowerShellProfile.ShellAdminStatus' -as [type]) {
    throw 'Start a fresh pwsh -NoProfile process to measure this revision.'
}
$root = Split-Path -Parent $PSScriptRoot
$file = 'Microsoft.PowerShell_profile.ps1'
$path = Join-Path -Path $root -ChildPath $file
$revision = $null
if ($InstalledProfile) {
    if ((Get-FileHash -LiteralPath $path).Hash -cne (Get-FileHash -LiteralPath $InstalledProfile).Hash) {
        throw 'The installed profile differs from the working copy.'
    }
    $path = (Resolve-Path -LiteralPath $InstalledProfile).ProviderPath
}
else {
    $revision = git -C $root rev-parse HEAD
    if ($LASTEXITCODE -ne 0) { throw 'Cannot identify the revision.' }
    git -C $root diff --quiet HEAD -- $file
    if ($LASTEXITCODE -ne 0) { throw 'The tested profile must match HEAD.' }
}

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
if (-not $Context) {
    $Context = if ($enabled) { 'ElevatedAdmin' } elseif ($member) { 'FilteredAdmin' } else { 'Standard' }
}

# Charger la seule fonction mesurée sans le profil personnel ni le workspace PSMux.
$tokens = $null
$parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref] $tokens, [ref] $parseErrors)
if ($parseErrors.Count) { throw 'The tested profile contains syntax errors.' }
$command = $ast.Find({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-ShellAdminStatus'
}, $false)
if (-not $command) { throw 'Missing Get-ShellAdminStatus.' }
# Garder le chemin d'origine pour exercer le chargement de la DLL voisine.
Set-Item -LiteralPath Function:\Get-ShellAdminStatus -Value $command.Body.GetScriptBlock()
$compilation = Set-PSBreakpoint -Command Add-Type -Action { continue }
try {
    $status = Get-ShellAdminStatus
    $second = Get-ShellAdminStatus
}
finally { Remove-PSBreakpoint -Breakpoint $compilation }
$verified = $member -eq ($Context -ne 'Standard') -and $enabled -eq ($Context -eq 'ElevatedAdmin') -and
    $status.AccountAdmin -eq $member -and $status.IsShellElevated -eq $enabled -and
    $second.AccountAdmin -eq $member -and $second.IsShellElevated -eq $enabled
[pscustomobject]@{
    Commit = $revision
    ProfileHash = (Get-FileHash -LiteralPath $path).Hash
    Compilations = $compilation.HitCount
    PowerShell = $PSVersionTable.PSVersion.ToString()
    Context = $Context
    AdminGroupPresent = $member
    AdminRoleEnabled = $enabled
    AccountAdmin = $status.AccountAdmin
    IsShellElevated = $status.IsShellElevated
    Success = $verified
} | ConvertTo-Json
if (-not $verified) { throw 'Unexpected Windows context or profile status.' }
