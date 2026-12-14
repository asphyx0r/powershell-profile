#requires -Version 7.2.11
<#
.SYNOPSIS
    Compare les quatre plugins PSMux à un commit Git approuvé, sans les exécuter.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $PluginRoot,
    [Parameter(Mandatory)] [string] $ReferenceRepository,
    [ValidatePattern('^[0-9a-fA-F]{40}$')]
    [string] $Revision = '0805ad25410d5d82be779bee6f95be7dd2fcfd77'
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path -LiteralPath $PluginRoot).ProviderPath
$reference = (Resolve-Path -LiteralPath $ReferenceRepository).ProviderPath
$plugins = 'ppm', 'psmux-continuum', 'psmux-logging', 'psmux-resurrect'
$scratch = New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N')))
try {
    $archive = Join-Path $scratch 'plugins.zip'
    git -C $reference archive --format=zip --output=$archive $Revision -- @plugins
    if ($LASTEXITCODE -ne 0) { throw "Cannot export the approved revision $Revision." }
    [IO.Compression.ZipFile]::ExtractToDirectory($archive, $scratch.FullName)
    foreach ($name in $plugins) {
        $copy = Join-Path $root $name
        if (-not (Test-Path -LiteralPath $copy -PathType Container)) { throw "Missing plugin: $name" }
        git diff --no-index --no-ext-diff --quiet --ignore-cr-at-eol -- (Join-Path $scratch $name) $copy
        if ($LASTEXITCODE -ne 0) { throw "Plugin differs from $Revision ($name)." }
    }
    Write-Output "Verified four PSMux plugins at $Revision."
}
finally { Remove-Item -LiteralPath $scratch.FullName -Recurse -Force }
