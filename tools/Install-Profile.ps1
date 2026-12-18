#Requires -Version 7.0

<#
.SYNOPSIS
Installs a PowerShell profile for the current user.

.DESCRIPTION
Installs a source profile in either the current-host profile or the all-hosts
profile. The default source is the repository profile. An existing target
profile is saved during replacement. The repository profile includes its
PSMux companion and local workspace settings. Downloaded-file marks are preserved.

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

function Get-ValidatedScriptHash([string] $Path, [ref] $AdminSource) {
    $bytes = [System.IO.MemoryStream]::new([System.IO.File]::ReadAllBytes($Path), $false)
    $reader = [System.IO.StreamReader]::new($bytes)
    try {
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput(
            $reader.ReadToEnd(), $Path, [ref] $null, [ref] $parseErrors
        )
        if ($parseErrors.Count -gt 0) {
            $first = $parseErrors[0]
            throw ('Invalid PowerShell syntax at {0}:{1}: {2}' -f $Path, $first.Extent.StartLineNumber, $first.Message)
        }
        if ($AdminSource) {
            # Only inspect the literal in the validated repository profile. Never invoke the source profile.
            $assignment = $ast.Find({
                param($node)
                $node -is [Management.Automation.Language.AssignmentStatementAst] -and
                    $node.Left.Extent.Text -eq '$adminSource' -and
                    $node.Right -is [Management.Automation.Language.CommandExpressionAst] -and
                    $node.Right.Expression -is [Management.Automation.Language.StringConstantExpressionAst]
            }, $true)
            if ($assignment) { $AdminSource.Value = $assignment.Right.Expression.Value }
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
    return "$TargetPath.bak-$timestamp-$([guid]::NewGuid().ToString('N'))"
}

function ConvertTo-ExtendedWindowsPath([string] $Path) {
    if ($Path.StartsWith('\\?\') -or $Path.StartsWith('\\.\')) { return $Path }
    if ($Path.StartsWith('\\')) { return '\\?\UNC\' + $Path.Substring(2) }
    return '\\?\' + $Path
}

function Get-ProfileDirectoryIdentity([string] $Directory) {
    if (-not $IsWindows) { return $Directory }
    if (-not ('PowerShellProfile.DirectoryIdentity' -as [type])) {
        Add-Type -Namespace PowerShellProfile -Name DirectoryIdentity -MemberDefinition @'
[DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
private static extern Microsoft.Win32.SafeHandles.SafeFileHandle CreateFileW(
    string path, uint access, System.IO.FileShare sharing, IntPtr security, System.IO.FileMode mode,
    uint flags, IntPtr template);

[DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
private static extern uint GetFinalPathNameByHandleW(
    Microsoft.Win32.SafeHandles.SafeFileHandle handle, System.Text.StringBuilder path, uint size, uint flags);

public static string GetFinalPath(string path)
{
    const uint directoryBackupSemantics = 0x02000000;
    const uint ntVolumeName = 2;
    var sharing = System.IO.FileShare.ReadWrite | System.IO.FileShare.Delete;
    using (var handle = CreateFileW(path, 0, sharing, IntPtr.Zero, System.IO.FileMode.Open,
                                    directoryBackupSemantics, IntPtr.Zero))
    {
        if (handle.IsInvalid)
        {
            throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
        }
        var buffer = new System.Text.StringBuilder(32768);
        uint length = GetFinalPathNameByHandleW(handle, buffer, (uint)buffer.Capacity, ntVolumeName);
        if (length == 0)
        {
            throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
        }
        if (length >= buffer.Capacity)
        {
            throw new System.IO.PathTooLongException(path);
        }
        return buffer.ToString();
    }
}
'@
    }
    $ancestor = Get-NearestExistingDirectory -Path $Directory
    $finalPath = [PowerShellProfile.DirectoryIdentity]::GetFinalPath((ConvertTo-ExtendedWindowsPath $ancestor))
    $remaining = [IO.Path]::GetRelativePath($ancestor, $Directory)
    if ($remaining -cne '.') { $finalPath = [IO.Path]::Combine($finalPath, $remaining) }
    return $finalPath.ToUpperInvariant()
}

function Enter-ProfileInstallLock([string] $Directory) {
    $key = Get-ProfileDirectoryIdentity -Directory $Directory
    $hash = [System.Security.Cryptography.SHA256]::Create()
    try { $digest = [BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($key))) }
    finally { $hash.Dispose() }
    $name = "PowerShellProfileInstall-$digest"
    if ($IsWindows) { $name = "Global\$name" }
    $created = $false
    $mutex = [Threading.Mutex]::new($true, $name, [ref] $created)
    if (-not $created) {
        try {
            if (-not $mutex.WaitOne(0)) {
                $timeout = [TimeSpan]::FromSeconds(30)
                Write-CliWarning "Waiting for another installation in: $Directory (up to 30 seconds)."
                if (-not $mutex.WaitOne($timeout)) {
                    throw "Timed out waiting for the installation lock in: $Directory"
                }
            }
        }
        catch [Threading.AbandonedMutexException] {
            # WaitOne grants ownership when the previous installer terminated unexpectedly.
            Write-CliWarning "The previous installer exited while holding the lock for '$Directory'."
        }
        catch {
            $mutex.Dispose()
            throw
        }
    }
    return $mutex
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

function Test-WindowsAdministrator([System.Security.Principal.WindowsIdentity] $Identity) {
    $principal = [System.Security.Principal.WindowsPrincipal]::new($Identity)
    return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-PrivilegeContext {
    if ($IsWindows) {
        $identity = $null
        try {
            $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
            $isPrivileged = Test-WindowsAdministrator -Identity $identity
        }
        catch {
            throw "Unable to determine Windows elevation status. $($_.Exception.Message)"
        }
        finally {
            if ($null -ne $identity) { $identity.Dispose() }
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

function Get-CompanionFilePlan(
    [string] $Label, [string] $SourcePath, [string] $TargetPath, [bool] $Required,
    [bool] $SharedDirectory, [switch] $KeepIdentical, [string] $Generated
) {
    $description = $Label.ToLowerInvariant()
    $sourceExists = Test-Path -LiteralPath $SourcePath -PathType Leaf
    $targetExists = Test-Path -LiteralPath $TargetPath -PathType Leaf
    if ($sourceExists) {
        Assert-ReadableFile $SourcePath
        if (Test-Path -LiteralPath $TargetPath -PathType Container) {
            throw "Target $description path is occupied by a directory: $TargetPath"
        }
    }
    elseif ($Required) {
        throw "Required $description file does not exist: $SourcePath"
    }
    else {
        Write-CliWarning "$Label file was not found and will not be installed: $SourcePath"
    }

    $hash = if ($sourceExists -and -not $Generated) { Get-ValidatedScriptHash -Path $SourcePath }
    $mark = if ($sourceExists -and -not $Generated) { Get-InternetMarkHash -Path $SourcePath }
    $inPlace = $sourceExists -and (Test-PathsEqual $SourcePath $TargetPath)
    $identical = $false
    if ($sourceExists -and $targetExists -and -not $inPlace -and ($SharedDirectory -or $KeepIdentical)) {
        $identical = $hash -ceq (Get-ProfileStreamHash -Path $TargetPath) -and
            $mark -ceq (Get-InternetMarkHash -Path $TargetPath)
        if ($SharedDirectory -and -not $identical) {
            Write-CliWarning "Replacing $([IO.Path]::GetFileName($TargetPath)) affects both Current and All profiles."
        }
    }

    $install = $sourceExists -and -not $inPlace -and -not $identical
    [pscustomobject]@{
        Label = $Label
        Generated = $Generated
        SourcePath = $SourcePath
        TargetPath = $TargetPath
        SourceExists = $sourceExists
        TargetExists = $targetExists
        InPlace = $inPlace
        Identical = $identical
        Install = $install
        Hash = $hash
        Mark = $mark
        AllowReadOnly = $false
        BackupPath = if ($install -and $targetExists) { Get-UniqueBackupPath $TargetPath }
        Change = [ProfileInstallChange]::new($TargetPath, $description)
    }
}

function Get-ProfileInstallationPlan([pscustomobject] $Options, [string] $TargetPath, [string] $TargetDirectory) {
    $repositoryProfilePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'Microsoft.PowerShell_profile.ps1'
    $sourcePath = Resolve-ProfileSource ($Options.Profile ?? $repositoryProfilePath)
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
    $psmuxTargetName = 'Initialize-PsmuxWorkspace.ps1'
    $companionDirectory = if ($usesRepositoryProfile) { $PSScriptRoot } else { $sourceDirectory }
    $psmuxSourcePath = Join-Path $companionDirectory $psmuxTargetName
    if (-not $usesRepositoryProfile -and -not (Test-Path -LiteralPath $psmuxSourcePath)) {
        $legacySource = Join-Path $sourceDirectory 'psmux-init.ps1'
        if (Test-Path -LiteralPath $legacySource -PathType Leaf) {
            $psmuxSourcePath = $legacySource
            $psmuxTargetName = if ($IsWindows) { 'Psmux-Init.ps1' } else { 'psmux-init.ps1' }
        }
    }
    $psmuxTargetPath = Join-Path $targetDirectory $psmuxTargetName
    $localName = 'Microsoft.PowerShell_profile.local.ps1'
    $otherScope = if ($Options.Target -ceq 'Current') { 'All' } else { 'Current' }
    $otherProfile = Resolve-ProfileTarget $otherScope
    $otherDirectory = [IO.Path]::GetDirectoryName($otherProfile)
    $sharedDirectory = $targetDirectoryExists -and (Test-Path -LiteralPath $otherProfile -PathType Leaf) -and
        ((Test-PathsEqual $targetDirectory $otherDirectory) -or
            (Get-ProfileDirectoryIdentity $targetDirectory) -ceq (Get-ProfileDirectoryIdentity $otherDirectory))

    $adminSource = $null
    $profileMark = Get-InternetMarkHash -Path $sourcePath
    $hashParameters = @{ Path = $sourcePath }
    if ($IsWindows -and $usesRepositoryProfile -and -not $profileMark) {
        $hashParameters.AdminSource = [ref] $adminSource
    }
    $context = [pscustomobject]@{
        ProfileHash = Get-ValidatedScriptHash @hashParameters
        ProfileMark = $profileMark
        AdminSource = $adminSource
        SourcePath = $sourcePath
        TargetScope = $Options.Target
        TargetPath = $targetPath
        TargetDirectory = $targetDirectory
        TargetDirectoryExists = $targetDirectoryExists
        TargetExists = $targetExists
        ProfileInPlace = $profileInPlace
        BackupPath = $backupPath
        Companions = @(
            Get-CompanionFilePlan -Label 'Companion' -SourcePath $psmuxSourcePath -TargetPath $psmuxTargetPath `
                -Required $usesRepositoryProfile -SharedDirectory $sharedDirectory
            Get-CompanionFilePlan -Label 'Local settings' -SourcePath (Join-Path $sourceDirectory $localName) `
                -TargetPath (Join-Path $targetDirectory $localName) -Required $usesRepositoryProfile `
                -SharedDirectory $sharedDirectory -KeepIdentical
            if ($adminSource) {
                Get-CompanionFilePlan -Label 'Admin DLL' -SourcePath $sourcePath -Required $true `
                    -TargetPath "$targetPath.admin.dll" -Generated 'Assembly'
                Get-CompanionFilePlan -Label 'Admin checksum' -SourcePath $sourcePath -Required $true `
                    -TargetPath "$targetPath.admin.dll.sha256" -Generated 'Checksum'
            }
        )
    }

    return $context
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
        [Console]::Out.WriteLine("  Backup action:    save replaced profile to $($Context.BackupPath)")
        [Console]::Out.WriteLine('  Install action:   replace the existing target profile')
    }
    else {
        [Console]::Out.WriteLine('  Backup action:    none; the target profile does not exist')
        [Console]::Out.WriteLine('  Install action:   create the target profile')
    }

    foreach ($file in $Context.Companions) {
        $label = $file.Label
        $description = $file.Change.Description
        $origin = if ($file.Generated) { "generate from $($file.SourcePath)" } else { $file.SourcePath }
        [Console]::Out.WriteLine("  $label source: $origin")
        [Console]::Out.WriteLine("  $label target: $($file.TargetPath)")
        $action = if (-not $file.SourceExists) { 'skip; source file does not exist' }
            elseif ($file.InPlace) { 'none; source is already at the target path' }
            elseif ($file.Identical) { "keep the identical $description file" }
            elseif ($file.TargetExists) {
                [Console]::Out.WriteLine("  $label backup: save replaced file to $($file.BackupPath)")
                "replace the existing $description file"
            }
            else {
                [Console]::Out.WriteLine("  $label backup: none; the target $description file does not exist")
                "install the $description file"
            }
        [Console]::Out.WriteLine("  $label action: $action")
    }

    if ($DryRun) {
        [Console]::Out.WriteLine('  Write checks:     skipped to preserve zero side effects')
    }
}

function Get-ProfileStreamHash([string] $Path) {
    $stream = [System.IO.File]::OpenRead($Path)
    try { (Get-FileHash -InputStream $stream -Algorithm SHA256 -ErrorAction Stop).Hash }
    finally { $stream.Dispose() }
}

function Get-InternetMarkHash([string] $Path) {
    if ($IsWindows) {
        try { Get-ProfileStreamHash -Path "${Path}:Zone.Identifier" }
        catch [System.IO.FileNotFoundException] { return $null }
    }
}

function Get-ProfileAlternateStreamHash([string] $Path) {
    $streams = [ordered]@{}
    if ($IsWindows) {
        # PowerShell enumerates streams with FindFirstStreamW, which needs the extended form for long paths.
        $streamPath = ConvertTo-ExtendedWindowsPath -Path $Path
        $items = Get-Item -LiteralPath $streamPath -Stream * -Force -ErrorAction Stop | Sort-Object -Property Stream
        foreach ($item in $items) {
            if ($item.Stream -cne ':$DATA') {
                $streams[$item.Stream] = Get-ProfileStreamHash -Path "${Path}:$($item.Stream)"
            }
        }
    }
    return $streams
}

function Get-InstalledFileState([string] $Path) {
    [pscustomobject]@{
        Hash = Get-ProfileStreamHash -Path $Path
        Streams = Get-ProfileAlternateStreamHash -Path $Path
        Attributes = [System.IO.File]::GetAttributes($Path)
        LastWriteTicks = [System.IO.File]::GetLastWriteTimeUtc($Path).Ticks
    }
}

class ProfileInstallChange {
    [string] $Path
    [string] $Description
    [pscustomobject] $State
    [bool] $Published
    [string] $BackupPath
    [string] $RecoveryPath
    [IO.FileStream] $Guard
    [bool] $Restored

    ProfileInstallChange([string] $path, [string] $description) {
        $this.Path = $path
        $this.Description = $description
    }
}

function Assert-ProfileFileState([string] $Path, [pscustomobject] $Expected) {
    $actual = Get-InstalledFileState -Path $Path
    if ($null -eq $Expected -or $actual.Hash -cne $Expected.Hash -or
        $actual.Attributes -ne $Expected.Attributes -or $actual.LastWriteTicks -ne $Expected.LastWriteTicks -or
        $actual.Streams.Count -ne $Expected.Streams.Count) {
        throw "The target differs from the verified staging file: $Path"
    }
    foreach ($stream in $Expected.Streams.Keys) {
        if ($actual.Streams[$stream] -cne $Expected.Streams[$stream]) {
            throw "The installed stream differs from the verified staging file: ${Path}:$stream"
        }
    }
}

function Save-ProfileRecoveryFile([ProfileInstallChange] $Change) {
    $recoveryPath = "$($Change.Path).recovery-$([guid]::NewGuid().ToString('N'))"
    [IO.File]::Move($Change.Path, $recoveryPath)
    $Change.RecoveryPath = $recoveryPath
    $Change.Guard = [IO.File]::Open($recoveryPath, 'Open', 'Read', 'Read, Delete')
    Assert-ProfileFileState -Path $recoveryPath -Expected $Change.State
}

function Restore-ProfileBackup([ProfileInstallChange] $Change) {
    if ($Change.BackupPath) {
        [IO.File]::Move($Change.BackupPath, $Change.Path)
    }
    elseif (Test-Path -LiteralPath $Change.Path -ErrorAction Stop) {
        throw "The initially absent target was recreated during rollback: '$($Change.Path)'."
    }
    $Change.Restored = $true
}

function Undo-ProfileInstallation(
    [ProfileInstallChange[]] $Changes,
    [System.Management.Automation.ErrorRecord] $InstallError,
    [bool] $VerboseLogging
) {
    $affected = @($Changes | Where-Object { $_.Published -or $_.BackupPath })
    try {
        # Capture and verify all affected targets before restoring any original. All moves refuse overwrite.
        foreach ($change in $affected) {
            if ($change.BackupPath -and -not [IO.File]::Exists($change.BackupPath)) {
                throw "Original backup is unavailable: '$($change.BackupPath)'."
            }
            if ($change.Published) {
                Write-DebugLog "Rolling back $($change.Description) file: $($change.Path)" $VerboseLogging
                Save-ProfileRecoveryFile -Change $change
            }
            elseif (Test-Path -LiteralPath $change.Path) {
                throw "Cannot restore the displaced original over an occupied target: '$($change.Path)'."
            }
        }
        foreach ($change in $affected) { Restore-ProfileBackup -Change $change }
        foreach ($change in $affected) {
            if ($change.RecoveryPath) {
                [IO.File]::Delete($change.RecoveryPath)
                $change.RecoveryPath = $null
            }
        }
    }
    catch {
        $rollbackError = $_
        $locations = foreach ($change in $Changes) {
            if ($change.RecoveryPath -and -not $change.Restored) {
                try {
                    [IO.File]::Move($change.RecoveryPath, $change.Path)
                    $change.RecoveryPath = $null
                }
                catch {
                    $moveError = $_
                    $moveError.Exception.Message
                }
            }
            $status = if ($change.Restored) { 'original state restored' }
                elseif ($change.Published) { 'published, inspect target' }
                elseif ($change.BackupPath) { 'original displaced' }
                else { 'not replaced' }
            $backup = if (-not $change.BackupPath) { 'none created' }
                elseif ($change.Restored) { "'$($change.BackupPath)' (moved back to target)" }
                else { "'$($change.BackupPath)'" }
            "$($change.Description) target: '$($change.Path)' ($status). Original backup: $backup."
            if ($change.RecoveryPath) { "Captured file: '$($change.RecoveryPath)'." }
        }
        throw ("{0} Rollback failed: {1} Manual recovery: {2}" -f
            $InstallError.Exception.Message, $rollbackError.Exception.Message, ($locations -join ' '))
    }
    finally {
        foreach ($change in $affected) {
            if ($null -ne $change.Guard) { $change.Guard.Dispose() }
        }
    }
}

function Copy-ProfileToStage(
    [string] $SourcePath, [string] $StagingPath, [string] $ValidatedHash, [string] $SourceMark
) {
    [IO.File]::Copy($SourcePath, $StagingPath, $true)
    if ($IsWindows) {
        $stagedFile = [IO.FileInfo]::new($StagingPath)
        if ($stagedFile.IsReadOnly) { $stagedFile.IsReadOnly = $false }
    }
    $state = Get-InstalledFileState -Path $StagingPath
    if ($state.Hash -cne $ValidatedHash) { throw "Source changed after syntax validation: $SourcePath" }
    if ($SourceMark -and $SourceMark -cne $state.Streams['Zone.Identifier']) {
        throw "The staging file did not preserve the source Internet mark: $SourcePath"
    }
    return $state
}

function Publish-StagedProfileFile(
    [ProfileInstallChange] $Change, [string] $StagingPath, [bool] $TargetExists, [bool] $AllowReadOnly,
    [string] $BackupPath
) {
    $targetPath = $Change.Path
    if (-not $TargetExists) {
        [IO.File]::Move($StagingPath, $targetPath)
        $Change.Published = $true
        return
    }
    if ($IsWindows -and [IO.FileInfo]::new($targetPath).IsReadOnly) {
        if (-not $AllowReadOnly) { throw "Target became read-only after confirmation: $targetPath" }
        [IO.File]::Move($targetPath, $BackupPath)
        $Change.BackupPath = $BackupPath
        [IO.File]::Move($StagingPath, $targetPath)
        $Change.Published = $true
        return
    }

    Assert-WritableFile -Path $targetPath
    $previousPath = Get-UniqueBackupPath -TargetPath $targetPath
    try { [IO.File]::Replace($StagingPath, $targetPath, $previousPath) }
    catch {
        $replaceError = $_
        if ([IO.File]::Exists($previousPath)) { $Change.BackupPath = $previousPath }
        throw $replaceError
    }
    $Change.Published = $true
    $Change.BackupPath = $previousPath
    $publishedWriteTime = [IO.File]::GetLastWriteTimeUtc($targetPath).Ticks
    try {
        [IO.File]::Move($previousPath, $BackupPath)
        $Change.BackupPath = $BackupPath
    }
    catch {
        $publishError = $_
        if (-not [IO.File]::Exists($previousPath)) { throw $publishError }
        Write-CliWarning ("Could not move backup to '{0}': {1} Original backup: '{2}'." -f
            $BackupPath, $publishError.Exception.Message, $previousPath)
    }
    if ($IsWindows) {
        # ReplaceFile retains the displaced file's attributes and any streams absent from staging.
        $Change.State.Attributes = [IO.File]::GetAttributes($Change.BackupPath)
        $originalStreams = Get-ProfileAlternateStreamHash -Path $Change.BackupPath
        foreach ($stream in $originalStreams.Keys) {
            if (-not $Change.State.Streams.Contains($stream)) {
                $Change.State.Streams[$stream] = $originalStreams[$stream]
                # NTFS stamps the replacement when it merges an inherited stream.
                $Change.State.LastWriteTicks = $publishedWriteTime
            }
        }
    }
}

function Install-StagedProfileFile(
    [ProfileInstallChange] $Change,
    [string] $SourcePath,
    [string] $ValidatedHash,
    [string] $SourceMark,
    [bool] $TargetExists,
    [bool] $AllowReadOnly,
    [string] $BackupPath,
    [bool] $VerboseLogging,
    [string] $TypeDefinition,
    [string] $Checksum
) {
    $targetDirectory = [IO.Path]::GetDirectoryName($Change.Path)
    Assert-ReadableFile -Path $SourcePath
    Initialize-TargetDirectory -Path $targetDirectory -VerboseLogging $VerboseLogging

    $extension = if ($TypeDefinition) { 'dll' } else { 'tmp' }
    $stagingPath = Join-Path $targetDirectory ".install-profile-stage-$([guid]::NewGuid().ToString('N')).$extension"
    if (-not $TypeDefinition) {
        [IO.File]::Open($stagingPath, 'CreateNew', 'Write', 'None').Dispose()
    }
    try {
        if ($TypeDefinition) {
            Add-Type -TypeDefinition $TypeDefinition -OutputAssembly $stagingPath -ErrorAction Stop
            $Change.State = Get-InstalledFileState -Path $stagingPath
        }
        elseif ($Checksum) {
            [IO.File]::WriteAllText($stagingPath, $Checksum)
            $Change.State = Get-InstalledFileState -Path $stagingPath
        }
        else {
            Write-DebugLog "Copying source $($Change.Description) to staging file: $stagingPath" $VerboseLogging
            $Change.State = Copy-ProfileToStage -SourcePath $SourcePath -StagingPath $stagingPath `
                -ValidatedHash $ValidatedHash -SourceMark $SourceMark
        }
        Write-DebugLog "Installing staged $($Change.Description) at: $($Change.Path)" $VerboseLogging
        Publish-StagedProfileFile -Change $Change -StagingPath $stagingPath -TargetExists $TargetExists `
            -AllowReadOnly $AllowReadOnly -BackupPath $BackupPath
        Assert-ProfileFileState -Path $Change.Path -Expected $Change.State
        if (-not $TypeDefinition -and -not $Checksum) {
            $null = Get-VerifiedFileHash -ExpectedPath $SourcePath -ActualPath $Change.Path
        }
    }
    finally {
        if ([IO.File]::Exists($stagingPath)) {
            Remove-Item -LiteralPath $stagingPath -Force -ErrorAction Stop
        }
    }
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

$installLock = $null
try {
    Write-DebugLog 'CLI arguments parsed successfully.' $options.Verbose
    if ($options.Force) {
        Write-CliWarning '--force is active; all interactive confirmations will be skipped.'
    }

    $targetPath = Resolve-ProfileTarget $options.Target
    $targetDirectory = [System.IO.Path]::GetDirectoryName($targetPath)
    if ([string]::IsNullOrWhiteSpace($targetDirectory)) {
        throw "Unable to resolve the target profile directory from: $targetPath"
    }
    if (-not $options.DryRun) {
        $installLock = Enter-ProfileInstallLock -Directory $targetDirectory
    }
    $context = Get-ProfileInstallationPlan -Options $options -TargetPath $targetPath -TargetDirectory $targetDirectory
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
    if ($context.ProfileInPlace -and -not $currentTargetExists) {
        throw "The source profile disappeared before installation: $targetPath"
    }
    if ($currentTargetExists -and -not $context.ProfileInPlace) {
        if (-not $context.TargetExists) {
            throw "The target profile appeared after validation: $targetPath"
        }
        $profileReadOnly = $IsWindows -and [System.IO.FileInfo]::new($targetPath).IsReadOnly
        if (-not $options.Force -and
            -not (Confirm-FileReplacement -Path $targetPath -Description 'profile' -ReadOnly $profileReadOnly)) {
            [Console]::Error.WriteLine('Operation cancelled: profile overwrite was not confirmed.')
            exit $ExitUserRefusal
        }
    }
    elseif (-not $currentTargetExists -and $context.TargetExists) {
        Write-CliWarning 'The target profile disappeared after validation; no backup will be created.'
        $context.BackupPath = $null
    }

    $filesToInstall = @($context.Companions | Where-Object Install)
    foreach ($file in $filesToInstall) {
        $description = $file.Change.Description
        if (Test-Path -LiteralPath $file.TargetPath -PathType Container) {
            throw "Target $description path is occupied by a directory: $($file.TargetPath)"
        }
        $exists = Test-Path -LiteralPath $file.TargetPath -PathType Leaf
        if ($exists -and -not $file.TargetExists) {
            throw "The target $description appeared after validation: $($file.TargetPath)"
        }
        $readOnly = $exists -and $IsWindows -and [System.IO.FileInfo]::new($file.TargetPath).IsReadOnly
        if ($exists -and -not $options.Force -and
            -not (Confirm-FileReplacement -Path $file.TargetPath -Description $description -ReadOnly $readOnly)) {
            [Console]::Error.WriteLine("Operation cancelled: $description overwrite was not confirmed.")
            exit $ExitUserRefusal
        }
        $file.TargetExists = $exists
        $file.AllowReadOnly = $options.Force -or $readOnly
        if (-not $exists) { $file.BackupPath = $null }
    }

    $profileChange = [ProfileInstallChange]::new($targetPath, 'profile')
    try {
        foreach ($file in $filesToInstall) {
            $parameters = @{
                Change = $file.Change
                SourcePath = $file.SourcePath
                ValidatedHash = $file.Hash
                SourceMark = $file.Mark
                AllowReadOnly = $file.AllowReadOnly
                TargetExists = $file.TargetExists
                BackupPath = $file.BackupPath
                VerboseLogging = $options.Verbose
            }
            if ($file.Generated -eq 'Assembly') {
                $parameters.TypeDefinition = $context.AdminSource
                $assemblyChange = $file.Change
            }
            elseif ($file.Generated -eq 'Checksum') {
                $sourceBytes = [Text.Encoding]::UTF8.GetBytes($context.AdminSource)
                $sourceHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($sourceBytes))
                $parameters.Checksum = "$([System.Environment]::Version.Major) $sourceHash $($assemblyChange.State.Hash)"
            }
            Install-StagedProfileFile @parameters
        }
        if (-not $context.ProfileInPlace) {
            $parameters = @{
                Change = $profileChange
                SourcePath = $context.SourcePath
                ValidatedHash = $context.ProfileHash
                SourceMark = $context.ProfileMark
                AllowReadOnly = $options.Force -or $profileReadOnly
                TargetExists = $currentTargetExists
                BackupPath = $context.BackupPath
                VerboseLogging = $options.Verbose
            }
            Install-StagedProfileFile @parameters
        }
    }
    catch {
        $installError = $_
        $changes = @($profileChange) + @($context.Companions.Change)
        Undo-ProfileInstallation -Changes $changes -InstallError $installError `
            -VerboseLogging $options.Verbose
        throw $installError
    }

    if ($context.ProfileInPlace) {
        [Console]::Out.WriteLine('The source profile is already located at the selected target path.')
        if ($filesToInstall.Count -eq 0) { [Console]::Out.WriteLine('No changes are required.') }
    }
    else {
        [Console]::Out.WriteLine('Profile installed successfully.')
    }
    [Console]::Out.WriteLine("Source: $($context.SourcePath)")
    [Console]::Out.WriteLine("Target: $targetPath")
    if ($profileChange.BackupPath) {
        [Console]::Out.WriteLine("Backup: $($profileChange.BackupPath)")
    }

    foreach ($file in $context.Companions) {
        if ($file.Change.Published) {
            [Console]::Out.WriteLine("$($file.Label): $($file.TargetPath)")
            if ($file.Change.BackupPath) {
                [Console]::Out.WriteLine("$($file.Label) backup: $($file.Change.BackupPath)")
            }
        }
        elseif ($file.InPlace) {
            [Console]::Out.WriteLine("$($file.Label): $($file.TargetPath) (already in place)")
        }
    }

    exit $ExitSuccess
}
catch {
    Write-CliError -Message $_.Exception.Message
    exit $ExitRuntimeError
}
finally {
    if ($null -ne $installLock) {
        $installLock.ReleaseMutex()
        $installLock.Dispose()
    }
}
