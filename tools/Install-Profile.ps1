#Requires -Version 7.0

<#
.SYNOPSIS
Installs a PowerShell profile for the current user.

.DESCRIPTION
Installs a source profile in either the current-host profile or the all-hosts
profile. The default source is the repository profile. An existing target
profile is backed up before replacement.

.NOTES
--force bypasses all interactive confirmations. It can overwrite an existing
profile without further confirmation and must therefore be used carefully.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Set-Variable -Name ScriptName -Value 'install-profile.ps1' -Option Constant -Scope Script
Set-Variable -Name ScriptVersion -Value '1.0.0' -Option Constant -Scope Script
Set-Variable -Name ExitSuccess -Value 0 -Option Constant -Scope Script
Set-Variable -Name ExitRuntimeError -Value 1 -Option Constant -Scope Script
Set-Variable -Name ExitCliError -Value 2 -Option Constant -Scope Script
Set-Variable -Name ExitUserRefusal -Value 3 -Option Constant -Scope Script

function Write-CliHelp {
    $helpText = @"
$ScriptName v$ScriptVersion

usage: install-profile.ps1 [-h] [--version] [--dry-run] [-v]
                           [-t {Current,All}] [-p PROFILE] [--force]

Install a PowerShell profile for the current user.

options:
  -h, --help                  show this help message and exit
  --version                   show version and exit
  --dry-run                   show the installation plan without side effects
  -v, --verbose               enable DEBUG console logging
  -t, --target {Current,All}   set the PowerShell profile target scope
  -p, --profile PROFILE       set the source profile (default: repository profile)
  --force                     skip user validation (CAUTION: script will overwrite existing files)
"@
    [Console]::Out.WriteLine($helpText.TrimEnd())
}

function Write-CliError([string] $Message, [switch] $ShowHelpHint) {
    [Console]::Error.WriteLine("error: $Message")
    if ($ShowHelpHint) {
        [Console]::Error.WriteLine("Try '$ScriptName -h' for help.")
    }
}

function Write-CliWarning([string] $Message) {
    [Console]::Error.WriteLine("WARNING: $Message")
}

function Write-DebugLog([string] $Message, [bool] $Enabled) {
    if ($Enabled) {
        $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
        [Console]::Error.WriteLine("[$timestamp] DEBUG: $Message")
    }
}

function Get-NextCliValue(
    [string[]] $Arguments,
    [int] $Index,
    [string] $OptionName
) {
    if (($Index + 1) -ge $Arguments.Count) {
        throw [System.ArgumentException]::new("argument '$OptionName' requires a value")
    }

    $value = $Arguments[$Index + 1]
    if (
        [string]::IsNullOrWhiteSpace($value) -or
        $value.StartsWith('-', [System.StringComparison]::Ordinal)
    ) {
        throw [System.ArgumentException]::new("argument '$OptionName' requires a value")
    }
    return $value
}

function Assert-TargetValue([AllowEmptyString()][string] $Value) {
    if (($Value -cne 'Current') -and ($Value -cne 'All')) {
        throw [System.ArgumentException]::new(
            "invalid value '$Value' for '-t, --target'; expected one of {Current,All}"
        )
    }
}

function ConvertFrom-CliArgument([string[]] $Arguments) {
    $target = 'Current'
    $profilePath = $null
    $dryRun = $false
    $verboseLogging = $false
    $force = $false

    for ($index = 0; $index -lt $Arguments.Count; $index++) {
        $argument = $Arguments[$index]

        if ($argument -ceq '--dry-run') {
            $dryRun = $true
            continue
        }
        if (($argument -ceq '-v') -or ($argument -ceq '--verbose')) {
            $verboseLogging = $true
            continue
        }
        if ($argument -ceq '--force') {
            $force = $true
            continue
        }
        if (($argument -ceq '-t') -or ($argument -ceq '--target')) {
            $target = Get-NextCliValue -Arguments $Arguments -Index $index -OptionName '-t, --target'
            $index++
            continue
        }
        if (
            $argument.StartsWith('-t=', [System.StringComparison]::Ordinal) -or
            $argument.StartsWith('--target=', [System.StringComparison]::Ordinal)
        ) {
            $target = $argument.Substring($argument.IndexOf('=') + 1)
            if ([string]::IsNullOrWhiteSpace($target)) {
                throw [System.ArgumentException]::new(
                    "argument '-t, --target' requires a value"
                )
            }
            continue
        }
        if (($argument -ceq '-p') -or ($argument -ceq '--profile')) {
            $profilePath = Get-NextCliValue -Arguments $Arguments -Index $index -OptionName '-p, --profile'
            $index++
            continue
        }
        if (
            $argument.StartsWith('-p=', [System.StringComparison]::Ordinal) -or
            $argument.StartsWith('--profile=', [System.StringComparison]::Ordinal)
        ) {
            $profilePath = $argument.Substring($argument.IndexOf('=') + 1)
            if ([string]::IsNullOrWhiteSpace($profilePath)) {
                throw [System.ArgumentException]::new(
                    "argument '-p, --profile' requires a value"
                )
            }
            continue
        }

        throw [System.ArgumentException]::new("unrecognized argument '$argument'")
    }

    Assert-TargetValue $target
    return [pscustomobject]@{
        Target = $target
        Profile = $profilePath
        DryRun = $dryRun
        Verbose = $verboseLogging
        Force = $force
    }
}

function Assert-ReadableFile([string] $Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "File does not exist: $Path"
    }

    $stream = $null
    try {
        $stream = [System.IO.File]::Open(
            $Path,
            [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Read,
            [System.IO.FileShare]::ReadWrite
        )
    }
    catch {
        throw "File is not readable: $Path. $($_.Exception.Message)"
    }
    finally {
        if ($null -ne $stream) {
            $stream.Dispose()
        }
    }
}

function Get-ValidatedScriptHash([string] $Path) {
    $bytes = [System.IO.MemoryStream]::new([System.IO.File]::ReadAllBytes($Path), $false)
    $reader = [System.IO.StreamReader]::new($bytes)
    try {
        $parseErrors = $null
        $null = [System.Management.Automation.Language.Parser]::ParseInput(
            $reader.ReadToEnd(), $Path, [ref] $null, [ref] $parseErrors
        )
        if ($parseErrors.Count -gt 0) {
            $first = $parseErrors[0]
            throw ('Invalid PowerShell syntax at {0}:{1}: {2}' -f $Path, $first.Extent.StartLineNumber, $first.Message)
        }
        $bytes.Position = 0
        return (Get-FileHash -InputStream $bytes -Algorithm SHA256 -ErrorAction Stop).Hash
    }
    finally {
        $reader.Dispose()
    }
}

function Assert-WritableFile([string] $Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "File does not exist: $Path"
    }

    $stream = $null
    try {
        $stream = [System.IO.File]::Open(
            $Path,
            [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Write,
            [System.IO.FileShare]::Read
        )
    }
    catch {
        throw "File is not writable: $Path. $($_.Exception.Message)"
    }
    finally {
        if ($null -ne $stream) {
            $stream.Dispose()
        }
    }
}

function Assert-WritableDirectory([string] $Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        throw "Directory does not exist: $Path"
    }

    $probePath = Join-Path $Path ".install-profile-write-test-$([guid]::NewGuid().ToString('N')).tmp"
    if (Test-Path -LiteralPath $probePath) {
        throw "Temporary write-test file already exists: $probePath"
    }

    $stream = $null
    try {
        $stream = [System.IO.File]::Open(
            $probePath,
            [System.IO.FileMode]::CreateNew,
            [System.IO.FileAccess]::Write,
            [System.IO.FileShare]::None
        )
        $stream.WriteByte(0)
    }
    catch {
        throw "Directory is not writable: $Path. $($_.Exception.Message)"
    }
    finally {
        if ($null -ne $stream) {
            $stream.Dispose()
        }
        if (Test-Path -LiteralPath $probePath -PathType Leaf) {
            Remove-Item -LiteralPath $probePath -Force -ErrorAction Stop
        }
    }
}

function Get-CurrentFileSystemDirectory {
    $location = Get-Location
    if ($location.Provider.Name -cne 'FileSystem') {
        throw 'The current location must use the FileSystem provider.'
    }
    if (-not (Test-Path -LiteralPath $location.ProviderPath -PathType Container)) {
        throw "Current directory does not exist: $($location.ProviderPath)"
    }
    return $location.ProviderPath
}

function Resolve-ProfileSource([string] $Path) {
    $candidatePath = if ([System.IO.Path]::IsPathFullyQualified($Path)) {
        $Path
    }
    else {
        $currentDirectory = Get-CurrentFileSystemDirectory
        Join-Path $currentDirectory $Path
    }
    $fullPath = [System.IO.Path]::GetFullPath($candidatePath)

    if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf)) {
        throw "Profile source file does not exist: $fullPath"
    }

    $resolvedPath = (Resolve-Path -LiteralPath $fullPath -ErrorAction Stop).ProviderPath
    Assert-ReadableFile $resolvedPath
    return $resolvedPath
}

function Resolve-ProfileTarget([string] $Target) {
    $targetPath = if ($Target -ceq 'Current') {
        $PROFILE.CurrentUserCurrentHost
    }
    else {
        $PROFILE.CurrentUserAllHosts
    }

    if ([string]::IsNullOrWhiteSpace($targetPath)) {
        throw "PowerShell did not provide a profile path for target '$Target'."
    }
    return [System.IO.Path]::GetFullPath($targetPath)
}

function Get-NearestExistingDirectory([string] $Path) {
    $directory = [System.IO.DirectoryInfo]::new([System.IO.Path]::GetFullPath($Path))

    while ($null -ne $directory) {
        if (Test-Path -LiteralPath $directory.FullName -PathType Container) {
            return $directory.FullName
        }
        if (Test-Path -LiteralPath $directory.FullName -PathType Leaf) {
            throw "A file blocks the target directory path: $($directory.FullName)"
        }
        $directory = $directory.Parent
    }
    throw "No existing parent directory was found for: $Path"
}

function Initialize-TargetDirectory([string] $Path, [bool] $VerboseLogging) {
    if (Test-Path -LiteralPath $Path -PathType Container) {
        Write-DebugLog "Target directory exists: $Path" $VerboseLogging
        Assert-WritableDirectory $Path
        return
    }
    if (Test-Path -LiteralPath $Path -PathType Leaf) {
        throw "Target directory path is occupied by a file: $Path"
    }

    $existingParent = Get-NearestExistingDirectory $Path
    Assert-WritableDirectory $existingParent
    Write-DebugLog "Creating target directory: $Path" $VerboseLogging
    New-Item -ItemType Directory -Path $Path -Force -ErrorAction Stop | Out-Null

    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        throw "Target directory was not created: $Path"
    }
    Assert-WritableDirectory $Path
}

function Get-UniqueBackupPath([string] $TargetPath) {
    $timestamp = Get-Date -Format 'yyyy-MM-dd_HH-mm-ss'
    $basePath = "$TargetPath.bak-$timestamp"
    $candidatePath = $basePath
    $suffix = 1

    while (Test-Path -LiteralPath $candidatePath) {
        $candidatePath = "$basePath-$suffix"
        $suffix++
    }
    return $candidatePath
}

function Test-PathsEqual([string] $FirstPath, [string] $SecondPath) {
    $comparison = if ($IsWindows) {
        [System.StringComparison]::OrdinalIgnoreCase
    }
    else {
        [System.StringComparison]::Ordinal
    }
    return [string]::Equals(
        [System.IO.Path]::GetFullPath($FirstPath),
        [System.IO.Path]::GetFullPath($SecondPath),
        $comparison
    )
}

function Get-VerifiedFileHash([string] $ExpectedPath, [string] $ActualPath) {
    Assert-ReadableFile $ExpectedPath
    Assert-ReadableFile $ActualPath
    $expectedHash = Get-FileHash -LiteralPath $ExpectedPath -Algorithm SHA256 -ErrorAction Stop
    $actualHash = Get-FileHash -LiteralPath $ActualPath -Algorithm SHA256 -ErrorAction Stop

    if ($expectedHash.Hash -cne $actualHash.Hash) {
        throw "File verification failed: '$ActualPath' differs from '$ExpectedPath'."
    }
    return $actualHash.Hash
}

function Get-PrivilegeContext {
    if ($IsWindows) {
        try {
            $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
            $principal = [System.Security.Principal.WindowsPrincipal]::new($identity)
            $isPrivileged = $principal.IsInRole(
                [System.Security.Principal.WindowsBuiltInRole]::Administrator
            )
        }
        catch {
            throw "Unable to determine Windows elevation status. $($_.Exception.Message)"
        }
        return [pscustomobject]@{
            IsPrivileged = $isPrivileged
            Warning = 'The script is running as an elevated Windows Administrator.'
        }
    }

    if ($IsLinux) {
        $idCommand = Get-Command -Name 'id' -CommandType Application -ErrorAction SilentlyContinue
        if ($null -eq $idCommand) {
            throw "Unable to determine Linux root status because the 'id' command is unavailable."
        }
        if (-not (Test-Path -LiteralPath $idCommand.Path -PathType Leaf)) {
            throw "The resolved 'id' command does not exist: $($idCommand.Path)"
        }

        $uidOutput = & $idCommand.Path -u 2>$null
        $idExitCode = $LASTEXITCODE
        if ($idExitCode -ne 0) {
            throw "Unable to determine Linux root status; 'id -u' returned $idExitCode."
        }
        $uid = ([string]$uidOutput).Trim()
        return [pscustomobject]@{
            IsPrivileged = ($uid -ceq '0')
            Warning = 'The script is running as the Linux root account.'
        }
    }

    return [pscustomobject]@{ IsPrivileged = $false; Warning = '' }
}

function Confirm-CliAction([string] $Message) {
    try {
        $response = Read-Host -Prompt "$Message Enter Y to continue"
    }
    catch {
        return $false
    }
    return ($response -ceq 'Y')
}

function Confirm-FileReplacement([string] $Path, [string] $Description, [bool] $ReadOnly) {
    if ($ReadOnly) {
        return (Confirm-CliAction "Continue and overwrite the existing $Description (read-only): ${Path}?")
    }
    return (Confirm-CliAction "Continue and overwrite the existing ${Description}: ${Path}?")
}

function Write-InstallationPlan([pscustomobject] $Context, [bool] $DryRun) {
    if ($DryRun) {
        [Console]::Out.WriteLine('DRY-RUN: no filesystem changes will be made.')
    }

    [Console]::Out.WriteLine('Execution plan:')
    [Console]::Out.WriteLine("  Source profile:   $($Context.SourcePath)")
    [Console]::Out.WriteLine("  Target scope:     $($Context.TargetScope)")
    [Console]::Out.WriteLine("  Target profile:   $($Context.TargetPath)")
    [Console]::Out.WriteLine("  Target directory: $($Context.TargetDirectory)")

    $directoryAction = if ($Context.TargetDirectoryExists) {
        'use the existing target directory'
    }
    else {
        'create the target directory'
    }
    [Console]::Out.WriteLine("  Directory action: $directoryAction")

    if ($Context.ProfileInPlace) {
        [Console]::Out.WriteLine('  Backup action:    none; the source profile is already at the target path')
        [Console]::Out.WriteLine('  Install action:   keep the profile in place')
    }
    elseif ($Context.TargetExists) {
        [Console]::Out.WriteLine("  Backup action:    copy existing profile to $($Context.BackupPath)")
        [Console]::Out.WriteLine('  Install action:   replace the existing target profile')
    }
    else {
        [Console]::Out.WriteLine('  Backup action:    none; the target profile does not exist')
        [Console]::Out.WriteLine('  Install action:   create the target profile')
    }

    if ($Context.ProfileInPlace -and (-not $Context.PsmuxSourceExists -or $Context.PsmuxPathsEqual)) {
        [Console]::Out.WriteLine('  Unblock action:   none; no file will be installed')
    }
    elseif ($IsWindows) {
        [Console]::Out.WriteLine('  Unblock action:   remove the downloaded-file mark when supported')
    }
    else {
        [Console]::Out.WriteLine('  Unblock action:   skipped on this operating system')
    }

    [Console]::Out.WriteLine("  Companion source: $($Context.PsmuxSourcePath)")
    [Console]::Out.WriteLine("  Companion target: $($Context.PsmuxTargetPath)")

    if (-not $Context.PsmuxSourceExists) {
        [Console]::Out.WriteLine('  Companion action: skip; source file does not exist')
    }
    elseif ($Context.PsmuxPathsEqual) {
        [Console]::Out.WriteLine('  Companion action: none; source is already at the target path')
    }
    elseif ($Context.PsmuxTargetExists) {
        [Console]::Out.WriteLine("  Companion backup: copy existing file to $($Context.PsmuxBackupPath)")
        [Console]::Out.WriteLine('  Companion action: replace the existing companion file')
    }
    else {
        [Console]::Out.WriteLine('  Companion backup: none; the target companion file does not exist')
        [Console]::Out.WriteLine('  Companion action: install the companion file')
    }

    if ($DryRun) {
        [Console]::Out.WriteLine('  Write checks:     skipped to preserve zero side effects')
    }
}

function Undo-ProfileFileInstall(
    [string] $Path,
    [string] $BackupPath,
    [string] $InstalledHash,
    [System.Management.Automation.ErrorRecord] $InstallError
) {
    try {
        Assert-ReadableFile $Path
        $currentHash = (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash
        if ($currentHash -cne $InstalledHash) {
            throw 'The target changed after installation.'
        }
        if ($BackupPath) {
            Assert-ReadableFile $BackupPath
            [System.IO.File]::Move($BackupPath, $Path, $true)
        }
        else {
            Remove-Item -LiteralPath $Path -Force -ErrorAction Stop
        }
    }
    catch {
        $rollbackError = $_
        $recovery = if ($BackupPath) { " Recovery backup: $BackupPath." } else { '' }
        throw ("{0} Rollback failed for '{1}': {2}{3}" -f
            $InstallError.Exception.Message, $Path, $rollbackError.Exception.Message, $recovery)
    }
}

function Install-StagedProfileFile(
    [string] $SourcePath,
    [string] $ValidatedHash,
    [string] $TargetPath,
    [bool] $TargetExists,
    [bool] $AllowReadOnly,
    [string] $BackupPath,
    [string] $Description,
    [bool] $VerboseLogging
) {
    $targetDirectory = [System.IO.Path]::GetDirectoryName($TargetPath)
    Assert-ReadableFile $SourcePath
    Initialize-TargetDirectory $targetDirectory $VerboseLogging

    $stagingPath = Join-Path $targetDirectory ".install-profile-stage-$([guid]::NewGuid().ToString('N')).tmp"
    if (Test-Path -LiteralPath $stagingPath) {
        throw "Staging path already exists: $stagingPath"
    }

    $backupCreated = $false
    $restoreAttributes = $null
    try {
        Write-DebugLog "Copying source $Description to staging file: $stagingPath" $VerboseLogging
        Copy-Item -LiteralPath $SourcePath -Destination $stagingPath -ErrorAction Stop
        if ($IsWindows) {
            $stagedFile = [System.IO.FileInfo]::new($stagingPath)
            if ($stagedFile.IsReadOnly) { $stagedFile.IsReadOnly = $false }
        }
        $installedHash = (Get-FileHash -LiteralPath $stagingPath -Algorithm SHA256 -ErrorAction Stop).Hash
        if ($installedHash -cne $ValidatedHash) {
            throw "Source changed after syntax validation: $SourcePath"
        }

        if ($TargetExists) {
            $attributes = [System.IO.File]::GetAttributes($TargetPath)
            $readOnly = $IsWindows -and $attributes.HasFlag([System.IO.FileAttributes]::ReadOnly)
            if ($readOnly -and -not $AllowReadOnly) {
                throw "Target became read-only after confirmation: $TargetPath"
            }
            Write-DebugLog "Backing up existing $Description to: $BackupPath" $VerboseLogging
            [System.IO.File]::Copy($TargetPath, $BackupPath)
            $backupCreated = $true
            $null = Get-VerifiedFileHash $TargetPath $BackupPath
            if ($readOnly) {
                [System.IO.File]::SetAttributes($TargetPath, $attributes -band (-bnot [System.IO.FileAttributes]::ReadOnly))
                $restoreAttributes = $attributes
            }
            Assert-WritableFile $TargetPath
        }
        Write-DebugLog "Installing staged $Description at: $TargetPath" $VerboseLogging
        [System.IO.File]::Move($stagingPath, $TargetPath, $TargetExists)
    }
    catch {
        $installError = $_
        if ($null -ne $restoreAttributes) {
            try {
                [System.IO.File]::SetAttributes($TargetPath, $restoreAttributes)
            }
            catch {
                $attributeError = $_
                throw ("{0} Could not restore attributes of '{1}': {2} Recovery backup: {3}." -f
                    $installError.Exception.Message, $TargetPath, $attributeError.Exception.Message, $BackupPath)
            }
        }
        if ($backupCreated) { Remove-Item -LiteralPath $BackupPath -Force -ErrorAction Stop }
        throw $installError
    }
    finally {
        if (Test-Path -LiteralPath $stagingPath -PathType Leaf) {
            Remove-Item -LiteralPath $stagingPath -Force -ErrorAction SilentlyContinue
        }
    }

    try {
        $null = Get-VerifiedFileHash $SourcePath $TargetPath
    }
    catch {
        $installError = $_
        Undo-ProfileFileInstall -Path $TargetPath -BackupPath $BackupPath -InstalledHash $installedHash `
            -InstallError $installError
        throw $installError
    }

    if ($IsWindows) {
        $unblockCommand = Get-Command -Name 'Unblock-File' -CommandType Cmdlet -ErrorAction SilentlyContinue
        if ($null -eq $unblockCommand) {
            Write-CliWarning "Unblock-File is unavailable; the $Description file was not unblocked."
        }
        else {
            try {
                Assert-WritableFile $TargetPath
                Unblock-File -LiteralPath $TargetPath -ErrorAction Stop
            }
            catch {
                $unblockError = $_
                Write-CliWarning "The $Description file could not be unblocked: $($unblockError.Exception.Message)"
            }
        }
    }
    return $installedHash
}

if ($args.Count -eq 0) {
    Write-CliError -Message 'No arguments were provided.' -ShowHelpHint
    exit $ExitCliError
}

foreach ($argument in $args) {
    if ($argument -ceq '--version') {
        [Console]::Out.WriteLine("v$ScriptVersion")
        exit $ExitSuccess
    }
}
foreach ($argument in $args) {
    if (($argument -ceq '-h') -or ($argument -ceq '--help')) {
        Write-CliHelp
        exit $ExitSuccess
    }
}

try {
    $options = ConvertFrom-CliArgument -Arguments ([string[]]$args)
}
catch [System.ArgumentException] {
    Write-CliError -Message $_.Exception.Message -ShowHelpHint
    exit $ExitCliError
}

try {
    Write-DebugLog 'CLI arguments parsed successfully.' $options.Verbose
    if ($options.Force) {
        Write-CliWarning '--force is active; all interactive confirmations will be skipped.'
    }

    $repositoryProfilePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'Microsoft.PowerShell_profile.ps1'
    $sourcePath = Resolve-ProfileSource ($options.Profile ?? $repositoryProfilePath)
    $targetPath = Resolve-ProfileTarget $options.Target
    $targetDirectory = [System.IO.Path]::GetDirectoryName($targetPath)
    if ([string]::IsNullOrWhiteSpace($targetDirectory)) {
        throw "Unable to resolve the target profile directory from: $targetPath"
    }
    if (Test-Path -LiteralPath $targetPath -PathType Container) {
        throw "Target profile path is occupied by a directory: $targetPath"
    }

    $targetDirectoryExists = Test-Path -LiteralPath $targetDirectory -PathType Container
    if (-not $targetDirectoryExists) {
        $null = Get-NearestExistingDirectory $targetDirectory
    }
    $targetExists = Test-Path -LiteralPath $targetPath -PathType Leaf
    $profileInPlace = Test-PathsEqual $sourcePath $targetPath
    $backupPath = if ($targetExists -and -not $profileInPlace) {
        Assert-ReadableFile $targetPath
        Get-UniqueBackupPath $targetPath
    }
    else {
        $null
    }

    $sourceDirectory = [System.IO.Path]::GetDirectoryName($sourcePath)
    if ([string]::IsNullOrWhiteSpace($sourceDirectory)) {
        throw "Unable to resolve the source profile directory from: $sourcePath"
    }

    $usesRepositoryProfile = Test-PathsEqual $sourcePath $repositoryProfilePath
    $psmuxSourcePath = if ($usesRepositoryProfile) {
        Join-Path $PSScriptRoot 'Initialize-PsmuxWorkspace.ps1'
    }
    else {
        Join-Path $sourceDirectory 'psmux-init.ps1'
    }
    $psmuxTargetName = if ($IsWindows -or $usesRepositoryProfile) { 'Psmux-Init.ps1' } else { 'psmux-init.ps1' }
    $psmuxTargetPath = Join-Path $targetDirectory $psmuxTargetName
    $psmuxSourceExists = Test-Path -LiteralPath $psmuxSourcePath -PathType Leaf
    $psmuxTargetExists = Test-Path -LiteralPath $psmuxTargetPath -PathType Leaf
    if ($psmuxSourceExists) {
        Assert-ReadableFile $psmuxSourcePath
        if (Test-Path -LiteralPath $psmuxTargetPath -PathType Container) {
            throw "Target companion path is occupied by a directory: $psmuxTargetPath"
        }
    }
    elseif ($usesRepositoryProfile) {
        throw "Required companion file does not exist: $psmuxSourcePath"
    }

    $profileHash = Get-ValidatedScriptHash -Path $sourcePath
    $psmuxHash = if ($psmuxSourceExists) { Get-ValidatedScriptHash -Path $psmuxSourcePath }
    $psmuxPathsEqual = $psmuxSourceExists -and (Test-PathsEqual $psmuxSourcePath $psmuxTargetPath)
    $psmuxBackupPath = if ($psmuxSourceExists -and $psmuxTargetExists -and -not $psmuxPathsEqual) {
        Get-UniqueBackupPath $psmuxTargetPath
    }
    else {
        $null
    }

    $context = [pscustomobject]@{
        SourcePath = $sourcePath
        TargetScope = $options.Target
        TargetPath = $targetPath
        TargetDirectory = $targetDirectory
        TargetDirectoryExists = $targetDirectoryExists
        TargetExists = $targetExists
        ProfileInPlace = $profileInPlace
        BackupPath = $backupPath
        PsmuxSourcePath = $psmuxSourcePath
        PsmuxSourceExists = $psmuxSourceExists
        PsmuxTargetPath = $psmuxTargetPath
        PsmuxTargetExists = $psmuxTargetExists
        PsmuxPathsEqual = $psmuxPathsEqual
        PsmuxBackupPath = $psmuxBackupPath
    }

    if (-not $psmuxSourceExists) {
        Write-CliWarning "psmux-init.ps1 was not found and will not be installed: $psmuxSourcePath"
    }

    $privilegeContext = Get-PrivilegeContext
    if ($privilegeContext.IsPrivileged) {
        Write-CliWarning $privilegeContext.Warning
    }

    Write-InstallationPlan $context $options.DryRun
    if ($options.DryRun) {
        [Console]::Out.WriteLine('Dry-run completed successfully.')
        exit $ExitSuccess
    }

    if ($privilegeContext.IsPrivileged -and -not $options.Force) {
        if (-not (Confirm-CliAction 'Continue with elevated privileges?')) {
            [Console]::Error.WriteLine('Operation cancelled: elevated execution was not confirmed.')
            exit $ExitUserRefusal
        }
    }

    if (Test-Path -LiteralPath $targetPath -PathType Container) {
        throw "Target profile path became a directory before installation: $targetPath"
    }

    $currentTargetExists = Test-Path -LiteralPath $targetPath -PathType Leaf
    $profileReadOnly = $false
    if ($profileInPlace -and -not $currentTargetExists) {
        throw "The source profile disappeared before installation: $targetPath"
    }
    if ($currentTargetExists -and -not $profileInPlace) {
        if (-not $targetExists) {
            Write-CliWarning "The target profile appeared after validation: $targetPath"
            $context.BackupPath = Get-UniqueBackupPath $targetPath
        }
        $profileReadOnly = $IsWindows -and [System.IO.FileInfo]::new($targetPath).IsReadOnly
        if (-not $options.Force -and
            -not (Confirm-FileReplacement -Path $targetPath -Description 'profile' -ReadOnly $profileReadOnly)) {
            [Console]::Error.WriteLine('Operation cancelled: profile overwrite was not confirmed.')
            exit $ExitUserRefusal
        }
    }
    elseif (-not $currentTargetExists -and $targetExists) {
        Write-CliWarning 'The target profile disappeared after validation; no backup will be created.'
        $context.BackupPath = $null
    }

    $installedCompanionHash = $null
    if ($psmuxSourceExists -and -not $psmuxPathsEqual) {
        if (Test-Path -LiteralPath $psmuxTargetPath -PathType Container) {
            throw "Target companion path is occupied by a directory: $psmuxTargetPath"
        }
        $currentPsmuxTargetExists = Test-Path -LiteralPath $psmuxTargetPath -PathType Leaf
        $psmuxReadOnly = $currentPsmuxTargetExists -and $IsWindows -and
            [System.IO.FileInfo]::new($psmuxTargetPath).IsReadOnly
        if ($currentPsmuxTargetExists -and -not $options.Force -and
            -not (Confirm-FileReplacement -Path $psmuxTargetPath -Description 'companion' -ReadOnly $psmuxReadOnly)) {
            [Console]::Error.WriteLine('Operation cancelled: companion overwrite was not confirmed.')
            exit $ExitUserRefusal
        }
        $context.PsmuxBackupPath = if ($currentPsmuxTargetExists) { Get-UniqueBackupPath $psmuxTargetPath }
        try {
            $installedCompanionHash = Install-StagedProfileFile -SourcePath $psmuxSourcePath -ValidatedHash $psmuxHash `
                -AllowReadOnly ($options.Force -or $psmuxReadOnly) `
                -TargetPath $psmuxTargetPath -TargetExists $currentPsmuxTargetExists -BackupPath $context.PsmuxBackupPath `
                -Description 'companion' -VerboseLogging $options.Verbose
        }
        catch {
            $companionError = $_
            throw "Could not install companion file '$psmuxTargetPath': $($companionError.Exception.Message)"
        }
    }

    try {
        if (-not $profileInPlace) {
            $null = Install-StagedProfileFile -SourcePath $sourcePath -ValidatedHash $profileHash `
                -AllowReadOnly ($options.Force -or $profileReadOnly) -TargetPath $targetPath `
                -TargetExists $currentTargetExists -BackupPath $context.BackupPath -Description 'profile' `
                -VerboseLogging $options.Verbose
        }
    }
    catch {
        $profileError = $_
        if ($installedCompanionHash) {
            Write-DebugLog "Rolling back companion file: $psmuxTargetPath" $options.Verbose
            Undo-ProfileFileInstall -Path $psmuxTargetPath -BackupPath $context.PsmuxBackupPath `
                -InstalledHash $installedCompanionHash -InstallError $profileError
        }
        throw $profileError
    }

    if ($profileInPlace) {
        [Console]::Out.WriteLine('The source profile is already located at the selected target path.')
        if (-not $installedCompanionHash) { [Console]::Out.WriteLine('No changes are required.') }
    }
    else {
        [Console]::Out.WriteLine('Profile installed successfully.')
    }
    [Console]::Out.WriteLine("Source: $sourcePath")
    [Console]::Out.WriteLine("Target: $targetPath")
    if ($context.BackupPath) {
        [Console]::Out.WriteLine("Backup: $($context.BackupPath)")
    }

    if ($installedCompanionHash) {
        [Console]::Out.WriteLine("Companion: $($context.PsmuxTargetPath)")
        if ($null -ne $context.PsmuxBackupPath) {
            [Console]::Out.WriteLine("Companion backup: $($context.PsmuxBackupPath)")
        }
    }
    elseif ($psmuxPathsEqual) {
        [Console]::Out.WriteLine("Companion: $($context.PsmuxTargetPath) (already in place)")
    }

    exit $ExitSuccess
}
catch {
    Write-CliError -Message $_.Exception.Message
    exit $ExitRuntimeError
}
