#Requires -Version 7.0

<#
.SYNOPSIS
Installs a PowerShell profile for the current user.

.DESCRIPTION
Installs a source profile in either the current-host profile or the all-hosts
profile. The default source is the repository profile. An existing target
profile is saved during replacement. Downloaded-file marks are preserved.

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

function Enter-ProfileInstallLock([string] $Directory, [bool] $VerboseLogging) {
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
            Write-DebugLog "Waiting for another installation in: $Directory" $VerboseLogging
            $null = $mutex.WaitOne()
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
        [Console]::Out.WriteLine("  Backup action:    save replaced profile to $($Context.BackupPath)")
        [Console]::Out.WriteLine('  Install action:   replace the existing target profile')
    }
    else {
        [Console]::Out.WriteLine('  Backup action:    none; the target profile does not exist')
        [Console]::Out.WriteLine('  Install action:   create the target profile')
    }

    [Console]::Out.WriteLine("  Companion source: $($Context.PsmuxSourcePath)")
    [Console]::Out.WriteLine("  Companion target: $($Context.PsmuxTargetPath)")

    if (-not $Context.PsmuxSourceExists) {
        [Console]::Out.WriteLine('  Companion action: skip; source file does not exist')
    }
    elseif ($Context.PsmuxPathsEqual) {
        [Console]::Out.WriteLine('  Companion action: none; source is already at the target path')
    }
    elseif ($Context.SharedCompanionUnchanged) {
        [Console]::Out.WriteLine('  Companion action: keep the identical shared companion')
    }
    elseif ($Context.PsmuxTargetExists) {
        [Console]::Out.WriteLine("  Companion backup: save replaced file to $($Context.PsmuxBackupPath)")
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

function Get-InstalledFileState([string] $Path) {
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
    [pscustomobject]@{
        Hash = Get-ProfileStreamHash -Path $Path
        Streams = $streams
        Attributes = [System.IO.File]::GetAttributes($Path)
        LastWriteTicks = [System.IO.File]::GetLastWriteTimeUtc($Path).Ticks
    }
}

function Undo-ProfileFileInstall(
    [string] $Path,
    [string] $BackupPath,
    [pscustomobject] $InstalledState,
    [System.Management.Automation.ErrorRecord] $InstallError
) {
    $recoveryPath = "$Path.recovery-$([guid]::NewGuid().ToString('N'))"
    $guard = $null
    try {
        # Capture the actual file before checking it. Every move back to the public name refuses overwrite.
        [System.IO.File]::Move($Path, $recoveryPath)
        $guard = [System.IO.File]::Open($recoveryPath, 'Open', 'Read', 'Read, Delete')
        $captured = Get-InstalledFileState -Path $recoveryPath
        if ((ConvertTo-Json $captured -Compress) -cne (ConvertTo-Json $InstalledState -Compress)) {
            throw 'The target changed after installation.'
        }
        if ($BackupPath) {
            [System.IO.File]::Move($BackupPath, $Path)
        }
        [System.IO.File]::Delete($recoveryPath)
    }
    catch {
        $rollbackError = $_
        $locations = "Target: '$Path'."
        if ($BackupPath) { $locations += " Original backup: '$BackupPath'." }
        if ([System.IO.File]::Exists($recoveryPath)) {
            try { [System.IO.File]::Move($recoveryPath, $Path) }
            catch {
                $moveError = $_
                $locations += " Captured file: '$recoveryPath'. $($moveError.Exception.Message)"
            }
        }
        throw ("{0} Rollback failed: {1} {2}" -f
            $InstallError.Exception.Message, $rollbackError.Exception.Message, $locations)
    }
    finally {
        if ($null -ne $guard) { $guard.Dispose() }
    }
}

function Install-StagedProfileFile(
    [string] $SourcePath,
    [string] $ValidatedHash,
    [string] $SourceMark,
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
    $previousPath = $null
    $reservation = [System.IO.File]::Open($stagingPath, 'CreateNew', 'Write', 'None')
    try {
        $reservation.Dispose()
        Write-DebugLog "Copying source $Description to staging file: $stagingPath" $VerboseLogging
        [System.IO.File]::Copy($SourcePath, $stagingPath, $true)
        if ($IsWindows) {
            $stagedFile = [System.IO.FileInfo]::new($stagingPath)
            if ($stagedFile.IsReadOnly) { $stagedFile.IsReadOnly = $false }
        }
        if ((Get-ProfileStreamHash -Path $stagingPath) -cne $ValidatedHash) {
            throw "Source changed after syntax validation: $SourcePath"
        }
        if ($SourceMark -and (Get-InternetMarkHash -Path $stagingPath) -cne $SourceMark) {
            throw "The staging file did not preserve the source Internet mark: $SourcePath"
        }

        Write-DebugLog "Installing staged $Description at: $TargetPath" $VerboseLogging
        if (-not $TargetExists) {
            [System.IO.File]::Move($stagingPath, $TargetPath)
        }
        elseif ($IsWindows -and [System.IO.FileInfo]::new($TargetPath).IsReadOnly) {
            if (-not $AllowReadOnly) { throw "Target became read-only after confirmation: $TargetPath" }
            # ReplaceFile rejects read-only files. Rename intact, then create without overwriting a competing edit.
            [System.IO.File]::Move($TargetPath, $BackupPath)
            try { [System.IO.File]::Move($stagingPath, $TargetPath) }
            catch {
                $moveError = $_
                try { [System.IO.File]::Move($BackupPath, $TargetPath) }
                catch {
                    $restoreError = $_
                    throw "$($moveError.Exception.Message) Original backup: '$BackupPath'. $($restoreError.Exception.Message)"
                }
                throw $moveError
            }
        }
        else {
            Assert-WritableFile $TargetPath
            # ReplaceFile saves the same object it displaces. Publish its backup without clobbering another backup.
            $previousPath = Get-UniqueBackupPath -TargetPath $TargetPath
            [System.IO.File]::Replace($stagingPath, $TargetPath, $previousPath)
            try { [System.IO.File]::Move($previousPath, $BackupPath) }
            catch {
                $publishError = $_
                if (-not [System.IO.File]::Exists($previousPath)) { throw $publishError }
                Write-CliWarning ("Could not move backup to '{0}': {1} Original backup: '{2}'." -f
                    $BackupPath, $publishError.Exception.Message, $previousPath)
                $BackupPath = $previousPath
            }
        }
    }
    catch {
        $installError = $_
        if ([System.IO.File]::Exists($previousPath)) {
            throw "$($installError.Exception.Message) Target: '$TargetPath'. Original backup: '$previousPath'."
        }
        throw $installError
    }
    finally {
        if ([System.IO.File]::Exists($stagingPath)) {
            Remove-Item -LiteralPath $stagingPath -Force -ErrorAction Stop
        }
    }

    try {
        $installedState = Get-InstalledFileState -Path $TargetPath
        if ($installedState.Hash -cne $ValidatedHash -or
            ($SourceMark -and $SourceMark -cne $installedState.Streams['Zone.Identifier'])) {
            throw 'Installed file differs from the verified staging file.'
        }
    }
    catch {
        $verificationError = $_
        $message = "$($verificationError.Exception.Message) Target: '$TargetPath'."
        if ($BackupPath) { $message += " Original backup: '$BackupPath'." }
        throw $message
    }
    try {
        $null = Get-VerifiedFileHash $SourcePath $TargetPath
    }
    catch {
        $installError = $_
        Undo-ProfileFileInstall -Path $TargetPath -BackupPath $BackupPath -InstalledState $installedState `
            -InstallError $installError
        throw $installError
    }
    return [pscustomobject]@{ State = $installedState; BackupPath = $BackupPath }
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
        $installLock = Enter-ProfileInstallLock -Directory $targetDirectory -VerboseLogging $options.Verbose
    }
    $repositoryProfilePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'Microsoft.PowerShell_profile.ps1'
    $sourcePath = Resolve-ProfileSource ($options.Profile ?? $repositoryProfilePath)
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
    $profileMark = Get-InternetMarkHash -Path $sourcePath
    $psmuxHash = if ($psmuxSourceExists) { Get-ValidatedScriptHash -Path $psmuxSourcePath }
    $psmuxMark = if ($psmuxSourceExists) { Get-InternetMarkHash -Path $psmuxSourcePath }
    $psmuxPathsEqual = $psmuxSourceExists -and (Test-PathsEqual $psmuxSourcePath $psmuxTargetPath)
    $sharedCompanionUnchanged = $false
    if ($psmuxSourceExists -and $psmuxTargetExists -and -not $psmuxPathsEqual) {
        $otherScope = if ($options.Target -ceq 'Current') { 'All' } else { 'Current' }
        $otherProfile = Resolve-ProfileTarget $otherScope
        $otherDirectory = [IO.Path]::GetDirectoryName($otherProfile)
        if ((Test-Path -LiteralPath $otherProfile -PathType Leaf) -and
            ((Test-PathsEqual $targetDirectory $otherDirectory) -or
                (Get-ProfileDirectoryIdentity $targetDirectory) -ceq (Get-ProfileDirectoryIdentity $otherDirectory))) {
            $sharedCompanionUnchanged = $psmuxHash -ceq (Get-ProfileStreamHash -Path $psmuxTargetPath) -and
                $psmuxMark -ceq (Get-InternetMarkHash -Path $psmuxTargetPath)
            if (-not $sharedCompanionUnchanged) {
                Write-CliWarning "Replacing $psmuxTargetName affects both Current and All profiles."
            }
        }
    }
    $installCompanion = $psmuxSourceExists -and -not $psmuxPathsEqual -and -not $sharedCompanionUnchanged
    $psmuxBackupPath = if ($installCompanion -and $psmuxTargetExists) {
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
        SharedCompanionUnchanged = $sharedCompanionUnchanged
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
            throw "The target profile appeared after validation: $targetPath"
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

    $installedCompanion = $null
    if ($installCompanion) {
        if (Test-Path -LiteralPath $psmuxTargetPath -PathType Container) {
            throw "Target companion path is occupied by a directory: $psmuxTargetPath"
        }
        $currentPsmuxTargetExists = Test-Path -LiteralPath $psmuxTargetPath -PathType Leaf
        if ($currentPsmuxTargetExists -and -not $psmuxTargetExists) {
            throw "The target companion appeared after validation: $psmuxTargetPath"
        }
        $psmuxReadOnly = $currentPsmuxTargetExists -and $IsWindows -and
            [System.IO.FileInfo]::new($psmuxTargetPath).IsReadOnly
        if ($currentPsmuxTargetExists -and -not $options.Force -and
            -not (Confirm-FileReplacement -Path $psmuxTargetPath -Description 'companion' -ReadOnly $psmuxReadOnly)) {
            [Console]::Error.WriteLine('Operation cancelled: companion overwrite was not confirmed.')
            exit $ExitUserRefusal
        }
        if (-not $currentPsmuxTargetExists) { $context.PsmuxBackupPath = $null }
        try {
            $installedCompanion = Install-StagedProfileFile -SourcePath $psmuxSourcePath -ValidatedHash $psmuxHash `
                -SourceMark $psmuxMark `
                -AllowReadOnly ($options.Force -or $psmuxReadOnly) `
                -TargetPath $psmuxTargetPath -TargetExists $currentPsmuxTargetExists -BackupPath $context.PsmuxBackupPath `
                -Description 'companion' -VerboseLogging $options.Verbose
            $context.PsmuxBackupPath = $installedCompanion.BackupPath
        }
        catch {
            $companionError = $_
            throw "Could not install companion file '$psmuxTargetPath': $($companionError.Exception.Message)"
        }
    }

    try {
        if (-not $profileInPlace) {
            $installedProfile = Install-StagedProfileFile -SourcePath $sourcePath -ValidatedHash $profileHash `
                -SourceMark $profileMark `
                -AllowReadOnly ($options.Force -or $profileReadOnly) -TargetPath $targetPath `
                -TargetExists $currentTargetExists -BackupPath $context.BackupPath -Description 'profile' `
                -VerboseLogging $options.Verbose
            $context.BackupPath = $installedProfile.BackupPath
        }
    }
    catch {
        $profileError = $_
        if ($installedCompanion) {
            Write-DebugLog "Rolling back companion file: $psmuxTargetPath" $options.Verbose
            Undo-ProfileFileInstall -Path $psmuxTargetPath -BackupPath $context.PsmuxBackupPath `
                -InstalledState $installedCompanion.State -InstallError $profileError
        }
        throw $profileError
    }

    if ($profileInPlace) {
        [Console]::Out.WriteLine('The source profile is already located at the selected target path.')
        if (-not $installedCompanion) { [Console]::Out.WriteLine('No changes are required.') }
    }
    else {
        [Console]::Out.WriteLine('Profile installed successfully.')
    }
    [Console]::Out.WriteLine("Source: $sourcePath")
    [Console]::Out.WriteLine("Target: $targetPath")
    if ($context.BackupPath) {
        [Console]::Out.WriteLine("Backup: $($context.BackupPath)")
    }

    if ($installedCompanion) {
        [Console]::Out.WriteLine("Companion: $($context.PsmuxTargetPath)")
        if ($context.PsmuxBackupPath) {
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
finally {
    if ($null -ne $installLock) {
        $installLock.ReleaseMutex()
        $installLock.Dispose()
    }
}
