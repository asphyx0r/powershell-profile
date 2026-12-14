#requires -Version 7.4
[CmdletBinding()]
param([string] $RuntimeVersion)

$ErrorActionPreference = 'Stop'
$versions = Import-PowerShellDataFile ./tools/ProfileValidationModuleVersions.psd1
$hashes = Import-PowerShellDataFile (Join-Path $PSScriptRoot 'archives.psd1')
$cache = [IO.Directory]::CreateDirectory((Join-Path $env:RUNNER_TEMP 'profile-cache'))
$reports = [IO.Directory]::CreateDirectory((Join-Path $env:RUNNER_TEMP 'profile-reports'))
$sha = git rev-parse HEAD
if ($LASTEXITCODE -ne 0 -or $sha -ne $env:GITHUB_SHA) { throw 'Unexpected checkout.' }
Set-Content -LiteralPath (Join-Path $reports 'commit.txt') -Value $sha

function Expand-VerifiedArchive($Name, $Uri, $Hash, $Destination) {
    if (-not $Hash) { throw "Missing pinned digest for $Name." }
    $archive = Join-Path $cache $Name
    if (-not (Test-Path -LiteralPath $archive -PathType Leaf)) {
        Invoke-WebRequest -Uri $Uri -OutFile $archive
    }
    if ((Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash -ne $Hash) {
        throw "Unexpected SHA-256 for $Name."
    }
    [IO.Compression.ZipFile]::ExtractToDirectory($archive, $Destination)
}

$modules = Join-Path $env:RUNNER_TEMP 'profile-modules'
foreach ($name in $versions.Keys) {
    $version = $versions[$name]
    $package = "$name.$version"
    $destination = Join-Path $modules "$name/$version"
    $uri = "https://www.powershellgallery.com/api/v2/package/$name/$version"
    Expand-VerifiedArchive -Name "$package.nupkg" -Uri $uri -Hash $hashes[$package] -Destination $destination
    $manifest = Import-PowerShellDataFile -LiteralPath (Join-Path $destination "$name.psd1")
    if ($manifest.ModuleVersion -ne $version) { throw "Unexpected $name module version." }
}
"PSModulePath=$modules$([IO.Path]::PathSeparator)$env:PSModulePath" >> $env:GITHUB_ENV

if ($RuntimeVersion) {
    $asset = "PowerShell-$RuntimeVersion-win-x64.zip"
    $release = "https://github.com/PowerShell/PowerShell/releases/download/v$RuntimeVersion"
    $destination = Join-Path $env:RUNNER_TEMP 'pwsh'
    Expand-VerifiedArchive -Name $asset -Uri "$release/$asset" -Hash $hashes[$RuntimeVersion] -Destination $destination
    $actual = & (Join-Path $destination 'pwsh.exe') -NoProfile -Command '$PSVersionTable.PSVersion.ToString()'
    if ($LASTEXITCODE -ne 0 -or $actual -ne $RuntimeVersion) { throw 'Unexpected runtime version.' }
    Set-Content -LiteralPath (Join-Path $reports 'runtime.txt') -Value $actual
}
