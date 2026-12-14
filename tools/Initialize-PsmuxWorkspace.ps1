<#
main
├── git
│   ├── pane 1 : MainToolsPath
│   └── pane 2 : CodexWorkspacePath
│
└── gdrive
    └── pane 1 : GDrivePath


codex
└── agent
    ├── pane 1 : agent
    └── pane 2 : shell
#>

[CmdletBinding(DefaultParameterSetName = 'Initialize')]
param(
    [Parameter(ParameterSetName = 'Initialize')]
    [hashtable] $Workspace = @{},

    [Parameter(Mandatory, ParameterSetName = 'Collect')]
    [ValidateNotNullOrEmpty()]
    [string] $CollectCodexCapture
)

function Assert-PsmuxCaptureAccess {
    [CmdletBinding()]
    param(
        [System.Security.AccessControl.FileSystemSecurity] $Security,
        [System.Security.Principal.SecurityIdentifier] $UserSid
    )

    $sidType = [System.Security.Principal.SecurityIdentifier]
    if ($Security.GetOwner($sidType) -ne $UserSid) {
        throw "Le journal PSMux doit appartenir à l'utilisateur courant."
    }
    $rules = $Security.GetAccessRules($true, $true, $sidType)
    if ($rules.Count -eq 0) { throw 'La DACL du journal PSMux est absente ou vide.' }
    foreach ($rule in $rules) {
        if ($rule.AccessControlType -eq 'Allow' -and $rule.IdentityReference -ne $UserSid) {
            throw "Le journal PSMux autorise l'accès à un autre compte."
        }
    }
}

function Get-PsmuxCaptureDirectory {
    [CmdletBinding()]
    [OutputType([System.IO.DirectoryInfo])]
    param(
        [string] $LiteralPath,
        [System.Security.Principal.SecurityIdentifier] $UserSid
    )

    if ($LiteralPath -notmatch '\A[A-Za-z]:[\\/]' -or $LiteralPath.Substring(2) -match '[\x00-\x1f:"<>|?*]' -or
        $LiteralPath -match '(?:\.| )(?:[\\/]|\z)') {
        throw 'LogDirectory doit être un chemin absolu local Windows sans composant ambigu.'
    }
    $base = [System.IO.DirectoryInfo]::new($LiteralPath)
    if ([System.IO.DriveInfo]::new($base.Root.FullName).DriveType -notin @('Fixed', 'Removable') -or
        -not $base.Exists) {
        throw 'LogDirectory doit être un répertoire local existant.'
    }
    for ($ancestor = $base; $null -ne $ancestor; $ancestor = $ancestor.Parent) {
        if ($ancestor.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            throw 'LogDirectory traverse un lien ou une jonction.'
        }
    }

    $directory = [System.IO.DirectoryInfo]::new([System.IO.Path]::Combine($base.FullName, 'psmux-codex-capture'))
    $security = [System.Security.AccessControl.DirectorySecurity]::new()
    $security.SetOwner($UserSid)
    $security.SetAccessRuleProtection($true, $false)
    $security.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new(
        $UserSid, 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow'
    ))
    # Create applique la DACL dès la création et conserve celle d'un répertoire déjà présent.
    [System.IO.FileSystemAclExtensions]::Create($directory, $security)
    $directory.Refresh()
    if ($directory.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw 'Le répertoire de capture est un lien ou une jonction.'
    }
    $actualSecurity = [System.IO.FileSystemAclExtensions]::GetAccessControl($directory)
    if (-not $actualSecurity.AreAccessRulesProtected) {
        throw 'Le répertoire de capture doit avoir une DACL privée protégée.'
    }
    Assert-PsmuxCaptureAccess -Security $actualSecurity -UserSid $UserSid
    $directory
}

function Open-PsmuxCaptureFile {
    [CmdletBinding()]
    [OutputType([System.IO.FileStream])]
    param(
        [string] $LiteralPath,
        [System.Security.Principal.SecurityIdentifier] $UserSid
    )

    $file = [System.IO.FileInfo]::new($LiteralPath)
    if ($file.Exists -and (Get-Item -LiteralPath $LiteralPath -Force -ErrorAction Stop).LinkType) {
        throw 'Les liens ne sont pas admis pour les fichiers de capture.'
    }
    if ($file.Attributes -ne -1 -and ($file.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
        throw 'Les points de réanalyse ne sont pas admis pour les fichiers de capture.'
    }
    $security = [System.Security.AccessControl.FileSecurity]::new()
    $security.SetOwner($UserSid)
    $security.SetAccessRuleProtection($true, $false)
    $security.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new(
        $UserSid, 'FullControl', 'Allow'
    ))
    $stream = [System.IO.FileSystemAclExtensions]::Create(
        $file, 'OpenOrCreate', 'Modify', 'Read', 4096, 'None', $security
    )
    try {
        $actualSecurity = [System.IO.FileSystemAclExtensions]::GetAccessControl($stream)
        Assert-PsmuxCaptureAccess -Security $actualSecurity -UserSid $UserSid
        if ($stream.Length -gt 5MB) { throw 'Un fichier de capture dépasse déjà 5 Mio.' }
        $stream
    }
    catch {
        $stream.Dispose()
        throw
    }
}

function Invoke-PsmuxCapture {
    [CmdletBinding()]
    param(
        [string] $LogDirectory,
        [System.IO.Stream] $InputStream
    )

    $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $current = $null
    $archive = $null
    try {
        $directory = Get-PsmuxCaptureDirectory -LiteralPath $LogDirectory -UserSid $identity.User
        $currentPath = [System.IO.Path]::Combine($directory.FullName, 'codex-capture.log')
        $archivePath = [System.IO.Path]::Combine($directory.FullName, 'codex-capture.previous.log')
        $current = Open-PsmuxCaptureFile -LiteralPath $currentPath -UserSid $identity.User
        $archive = Open-PsmuxCaptureFile -LiteralPath $archivePath -UserSid $identity.User
        if ($null -eq $InputStream) { return } # Précontrôle avant toute mutation de session.

        $buffer = [byte[]]::new(65536)
        $current.Position = $current.Length
        while (($length = $InputStream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $offset = 0
            while ($offset -lt $length) {
                if ($current.Position -eq 5MB) {
                    $current.Position = 0
                    $archive.Position = 0
                    $current.CopyTo($archive)
                    $archive.Flush()
                    $current.SetLength(0)
                }
                $count = [Math]::Min($length - $offset, 5MB - $current.Position)
                $current.Write($buffer, $offset, $count)
                $offset += $count
            }
            $current.Flush()
        }
    }
    finally {
        if ($null -ne $archive) { $archive.Dispose() }
        if ($null -ne $current) { $current.Dispose() }
        $identity.Dispose()
    }
}

if ($PSCmdlet.ParameterSetName -eq 'Collect') {
    Invoke-PsmuxCapture -LogDirectory $CollectCodexCapture -InputStream ([Console]::OpenStandardInput()) -ErrorAction Stop
    return
}

function Test-PsmuxInitInteractiveSession {
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    if ($env:POWERSHELL_PROFILE_SKIP_INTERACTIVE -eq '1' -or $Host.Name -ne 'ConsoleHost') {
        return $false
    }
    if (-not [Environment]::UserInteractive) { return $false }
    try {
        if ([Console]::IsInputRedirected -or [Console]::IsOutputRedirected) { return $false }
    }
    catch { return $false }

    $noExit = $false
    foreach ($argument in @([Environment]::GetCommandLineArgs() | Select-Object -Skip 1)) {
        $switchName = $argument.ToLowerInvariant()
        if ($switchName.Length -ge 5 -and '-noninteractive'.StartsWith($switchName)) { return $false }
        if ($switchName.Length -ge 4 -and '-noexit'.StartsWith($switchName)) { $noExit = $true }
        if (-not $switchName.StartsWith('-') -and $switchName -match '\.ps1$') { return $noExit }
        $startsPayload = (
            $switchName.Length -ge 2 -and (
                '-command'.StartsWith($switchName) -or '-file'.StartsWith($switchName) -or
                '-encodedcommand'.StartsWith($switchName) -or '-commandwithargs'.StartsWith($switchName) -or
                $switchName -in @('-ec', '-cwa')
            )
        )
        if ($startsPayload) {
            return $noExit
        }
    }
    return $true
}

if (-not (Test-PsmuxInitInteractiveSession) -or $env:TMUX) {
    return
}

# Strict SemVer publication version.
if (-not (Get-Variable -Name 'PsmuxInitVersion' -Scope Local -ErrorAction SilentlyContinue)) {
    New-Variable -Name 'PsmuxInitVersion' -Value '1.0.1' `
        -Option Constant -Scope Local
}

Write-Information -MessageData ('{0} v{1}' -f (Split-Path -Leaf $PSCommandPath), $PsmuxInitVersion) `
    -InformationAction Continue

function Invoke-PsmuxCommand {
    <#
    .SYNOPSIS
        Exécute l'exécutable psmux résolu et contrôle son code de sortie.
    .PARAMETER Interactive
        Conserve les flux natifs attachés au terminal, notamment pour attach.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $ExecutablePath,

        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [string[]] $ArgumentList,

        [ValidateNotNullOrEmpty()]
        [int[]] $AllowedExitCode = @(0),

        [switch] $Interactive
    )

    if ($ArgumentList.Count -eq 0) {
        throw 'Au moins un argument psmux est requis.'
    }

    $previousNativeErrorPreference = $PSNativeCommandUseErrorActionPreference
    $PSNativeCommandUseErrorActionPreference = $false
    try {
        if ($Interactive) {
            & $ExecutablePath @ArgumentList
            $exitCode = $LASTEXITCODE
            $output = @()
        }
        else {
            $output = @(& $ExecutablePath @ArgumentList 2>&1)
            $exitCode = $LASTEXITCODE
        }
    }
    catch {
        throw "Impossible d'exécuter psmux '$ExecutablePath' : $($_.Exception.Message)"
    }
    finally {
        $PSNativeCommandUseErrorActionPreference = $previousNativeErrorPreference
    }

    if ($AllowedExitCode -notcontains $exitCode) {
        $details = ($output | ForEach-Object { $_.ToString() }) -join [Environment]::NewLine
        $commandText = ($ArgumentList -join ' ')
        if ([string]::IsNullOrWhiteSpace($details)) {
            throw "psmux $commandText a échoué avec le code $exitCode."
        }
        throw "psmux $commandText a échoué avec le code $exitCode : $details"
    }

    if ($Interactive) { return }

    return [pscustomobject]@{
        ExitCode = [int] $exitCode
        Output   = @($output)
    }
}

function Test-PsmuxSession {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $ExecutablePath,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $Name
    )

    $result = Invoke-PsmuxCommand `
        -ExecutablePath $ExecutablePath `
        -ArgumentList @('has-session', '-t', $Name) `
        -AllowedExitCode @(0, 1)

    switch ($result.ExitCode) {
        0 { return $true }
        1 { return $false }
        default { throw "Code de sortie inattendu pour 'has-session -t $Name' : $($result.ExitCode)." }
    }
}

function Get-PsmuxInitApplicationPath {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $Name,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $MissingMessage
    )

    $command = Get-Command -Name $Name -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($null -eq $command) {
        throw $MissingMessage
    }
    return [string] $command.Source
}

function Get-PsmuxInitContext {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $PsmuxExecutablePath,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Directories
    )

    $context = @{ PsmuxExecutablePath = $PsmuxExecutablePath }
    foreach ($entry in $Directories.GetEnumerator()) {
        if ([string]::IsNullOrWhiteSpace([string] $entry.Value)) {
            throw "Le chemin '$($entry.Key)' est vide."
        }
        if (-not (Test-Path -LiteralPath $entry.Value -PathType Container)) {
            throw "Le répertoire '$($entry.Value)' requis par '$($entry.Key)' n'existe pas."
        }
        $context[$entry.Key] = (Resolve-Path -LiteralPath $entry.Value -ErrorAction Stop).ProviderPath
    }

    return [pscustomobject] $context
}

function Invoke-PsmuxSessionCleanup {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $ExecutablePath,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $Name
    )

    try {
        $null = Invoke-PsmuxCommand `
            -ExecutablePath $ExecutablePath `
            -ArgumentList @('kill-session', '-t', $Name) `
            -AllowedExitCode @(0, 1)
    }
    catch {
        Write-Warning "Nettoyage de la session psmux '$Name' impossible : $($_.Exception.Message)"
    }
}

function ConvertTo-PsmuxPaneId {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $PaneId,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $Context
    )

    $normalized = $PaneId.Trim()
    if ($normalized -notmatch '^%\d+$') {
        throw "Identifiant de pane psmux invalide pour $Context : '$PaneId'."
    }
    return $normalized
}

function Invoke-PsmuxMainSessionSetup {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [pscustomobject] $Prerequisites
    )

    $created = $false
    try {
        $null = Invoke-PsmuxCommand `
            -ExecutablePath $Prerequisites.PsmuxExecutablePath `
            -ArgumentList @('new-session', '-d', '-s', 'main', '-n', 'git', '-c', $Prerequisites.MainToolsPath)
        $created = $true

        $null = Invoke-PsmuxCommand `
            -ExecutablePath $Prerequisites.PsmuxExecutablePath `
            -ArgumentList @('split-window', '-t', 'main:git', '-v', '-l', '50%', '-c', $Prerequisites.CodexWorkspacePath, '-d')

        $null = Invoke-PsmuxCommand `
            -ExecutablePath $Prerequisites.PsmuxExecutablePath `
            -ArgumentList @('new-window', '-t', 'main', '-n', 'gdrive', '-c', $Prerequisites.GDrivePath)
    }
    catch {
        $creationError = $_
        if ($created) {
            Invoke-PsmuxSessionCleanup -ExecutablePath $Prerequisites.PsmuxExecutablePath -Name 'main'
        }
        throw $creationError
    }
}

function Get-PsmuxCaptureCommand {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string] $CompanionPath,

        [Parameter(Mandatory)]
        [string] $LogDirectory
    )

    # Le shell ne reçoit que des jetons Base64. Les deux chemins sont des arguments, jamais du code.
    $bootstrap = '& $args[0] -CollectCodexCapture $args[1] -ErrorAction Stop'
    $arguments = [System.Management.Automation.PSSerializer]::Serialize([object[]] @($CompanionPath, $LogDirectory))
    $encoding = [Text.Encoding]::Unicode
    $commandToken = [Convert]::ToBase64String($encoding.GetBytes($bootstrap))
    $argumentToken = [Convert]::ToBase64String($encoding.GetBytes($arguments))
    "pwsh -NoLogo -NoProfile -NonInteractive -EncodedArguments $argumentToken -EncodedCommand $commandToken"
}

function Invoke-PsmuxCodexSessionSetup {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [pscustomobject] $Prerequisites,

        [Parameter(Mandatory)]
        [string] $CodexExecutablePath,

        [string] $CaptureCommand
    )

    $created = $false
    try {
        $agentResult = Invoke-PsmuxCommand `
            -ExecutablePath $Prerequisites.PsmuxExecutablePath `
            -ArgumentList @(
                'new-session', '-d', '-P', '-s', 'codex', '-n', 'agent',
                '-x', '160', '-y', '45', '-c', $Prerequisites.CodexWorkspacePath,
                '-F', '#{pane_id}', '--', (Get-Process -Id $PID).Path, '-NoLogo'
            )
        $created = $true
        $agentPane = ConvertTo-PsmuxPaneId `
            -PaneId (($agentResult.Output | ForEach-Object { $_.ToString() }) -join '').Trim() `
            -Context 'session codex'
        $agentTarget = "codex:agent.$agentPane"

        $shellResult = Invoke-PsmuxCommand `
            -ExecutablePath $Prerequisites.PsmuxExecutablePath `
            -ArgumentList @(
                'split-window', '-t', $agentTarget, '-v', '-l', '25%',
                '-c', $Prerequisites.CodexWorkspacePath, '-d', '-P', '-F', '#{pane_id}'
            )
        $shellPane = ConvertTo-PsmuxPaneId `
            -PaneId (($shellResult.Output | ForEach-Object { $_.ToString() }) -join '').Trim() `
            -Context 'pane shell codex'
        $shellTarget = "codex:agent.$shellPane"

        $null = Invoke-PsmuxCommand `
            -ExecutablePath $Prerequisites.PsmuxExecutablePath `
            -ArgumentList @('select-pane', '-t', $agentTarget, '-T', 'agent: codex')
        $null = Invoke-PsmuxCommand `
            -ExecutablePath $Prerequisites.PsmuxExecutablePath `
            -ArgumentList @('select-pane', '-t', $shellTarget, '-T', 'shell')

        if ($CaptureCommand) {
            $null = Invoke-PsmuxCommand `
                -ExecutablePath $Prerequisites.PsmuxExecutablePath `
                -ArgumentList @('pipe-pane', '-t', $agentTarget, '-o', $CaptureCommand)
        }

        # Le premier panneau utilise le moteur courant. Échapper le chemin pour son invite PowerShell.
        $literal = [Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($CodexExecutablePath)
        $launch = "& '$literal'"
        $null = Invoke-PsmuxCommand `
            -ExecutablePath $Prerequisites.PsmuxExecutablePath `
            -ArgumentList @('send-keys', '-t', $agentTarget, $launch, 'Enter')
    }
    catch {
        $creationError = $_
        if ($created) {
            Invoke-PsmuxSessionCleanup -ExecutablePath $Prerequisites.PsmuxExecutablePath -Name 'codex'
        }
        throw $creationError
    }
}

function Invoke-PsmuxInitialization {
    [CmdletBinding()]
    param(
        [string] $MainToolsPath,

        [string] $CodexWorkspacePath,

        [string] $GDrivePath,

        [ValidateScript({ $_ -is [bool] })]
        [object] $EnableCodexCapture = $false,

        [string] $LogDirectory = $env:TEMP
    )

    $psmuxExecutablePath = Get-PsmuxInitApplicationPath `
        -Name 'psmux' `
        -MissingMessage 'psmux est introuvable dans PATH. Installez-le avec : winget install --id marlocarlo.psmux --exact'
    $mainExists = Test-PsmuxSession -ExecutablePath $psmuxExecutablePath -Name 'main'
    $codexExists = Test-PsmuxSession -ExecutablePath $psmuxExecutablePath -Name 'codex'

    $hasWorkspacePaths = $MainToolsPath -or $CodexWorkspacePath -or $GDrivePath
    if (-not $hasWorkspacePaths) {
        if (-not $mainExists) {
            Write-Warning "Impossible de créer main sans les chemins de Microsoft.PowerShell_profile.local.ps1."
            return
        }
        if (-not $codexExists) {
            Write-Warning "La session codex est absente. Rattachement à main."
        }
    }
    elseif (-not $mainExists -or -not $codexExists) {
        $directories = [ordered]@{}
        if (-not $mainExists) {
            $directories.MainToolsPath = $MainToolsPath
            $directories.GDrivePath = $GDrivePath
        }
        $directories.CodexWorkspacePath = $CodexWorkspacePath
        if (-not $codexExists) {
            $codexPath = Get-PsmuxInitApplicationPath -Name 'codex' `
                -MissingMessage 'Codex est introuvable dans PATH. Aucune session Codex ne sera créée.'
        }
        $prerequisites = Get-PsmuxInitContext -PsmuxExecutablePath $psmuxExecutablePath -Directories $directories

        $captureCommand = $null
        if ($EnableCodexCapture -and -not $codexExists) {
            $captureCommand = Get-PsmuxCaptureCommand -CompanionPath $PSCommandPath -LogDirectory $LogDirectory
            Invoke-PsmuxCapture -LogDirectory $LogDirectory -ErrorAction Stop
        }

        if (-not $mainExists) {
            Invoke-PsmuxMainSessionSetup -Prerequisites $prerequisites
        }
        if (-not $codexExists) {
            Invoke-PsmuxCodexSessionSetup -Prerequisites $prerequisites -CodexExecutablePath $codexPath `
                -CaptureCommand $captureCommand
        }
    }

    if ($hasWorkspacePaths) {
        $null = Invoke-PsmuxCommand `
            -ExecutablePath $psmuxExecutablePath `
            -ArgumentList @('select-window', '-t', 'main:git')
    }

    Invoke-PsmuxCommand `
        -ExecutablePath $psmuxExecutablePath `
        -ArgumentList @('attach', '-t', 'main') `
        -Interactive
}

Invoke-PsmuxInitialization @Workspace

# Alternative starts:
# psmux select-window -t 'main:gdrive'
# psmux attach -t main
#
# psmux attach -t codex
