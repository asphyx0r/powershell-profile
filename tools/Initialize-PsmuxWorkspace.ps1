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
    [string] $CollectCodexCapture,

    [Parameter(Mandatory, ParameterSetName = 'SessionStart')]
    [switch] $SaveCodexSession,

    [Parameter(Mandatory, ParameterSetName = 'Resume')]
    [ValidateNotNullOrEmpty()]
    [string] $ResumeCodex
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

function Get-PsmuxCodexAgent {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([string] $ExecutablePath)

    $format = '#{session_name}|#{window_name}|#{pane_id}|#{pane_title}|#{pane_current_command}|' +
        '#{session_attached}|#{pane_dead}|#{pane_in_mode}|#{alternate_on}|#{pane_current_path}|#{pane_pid}'
    $panes = Invoke-PsmuxCommand -ExecutablePath $ExecutablePath -ArgumentList @(
        'list-panes', '-t', 'codex:agent', '-F', $format
    )
    $agents = @($panes.Output -match '^codex\|agent\|%\d+\|agent: codex\|')
    if ($agents.Count -ne 1) { return }
    $fields = $agents[0] -split '\|'
    if ($fields.Count -ne 11 -or $fields[6] -ne '0') { return }
    [pscustomobject]@{
        Id = $fields[2]
        Command = $fields[4]
        Directory = $fields[9]
        ProcessId = $fields[10]
        Available = $fields[5] -eq '0' -and $fields[7] -eq '0' -and $fields[8] -eq '0'
    }
}

function Get-PsmuxCodexSessionId {
    [CmdletBinding()]
    [OutputType([string])]
    param($Record, [string] $Directory)

    $id = [guid]::Empty
    if ($Record.cwd -isnot [string] -or $Record.session_id -isnot [string] -or
        -not [guid]::TryParseExact($Record.session_id, 'D', [ref] $id) -or $id -eq [guid]::Empty) { return }

    # Codex peut transmettre le préfixe Windows de chemin étendu.
    $cwd = $Record.cwd -replace '^\\\\\?\\(?=[a-z]:\\)', ''
    if ([IO.Path]::IsPathFullyQualified($cwd) -and
        [IO.Path]::TrimEndingDirectorySeparator($cwd) -eq [IO.Path]::TrimEndingDirectorySeparator($Directory)) {
        return $id.ToString()
    }
}

function Save-PsmuxCodexSession {
    [CmdletBinding(SupportsShouldProcess)]
    param($EventData)

    if ($env:PSMUX_SESSION -cne 'codex' -or $env:TMUX_PANE -notmatch '^%\d+$' -or
        $EventData.hook_event_name -cne 'SessionStart' -or $EventData -is [array]) { return }

    $psmux = Get-PsmuxInitApplicationPath -Name 'psmux' -MissingMessage 'PSMux introuvable.'
    $agent = Get-PsmuxCodexAgent -ExecutablePath $psmux
    if ($agent.Id -ne $env:TMUX_PANE) { return }
    if ($agent.Command -notin 'codex', 'codex.exe') {
        # PSMux peut afficher un enfant de Codex pendant l'exécution du hook.
        if ($agent.Command -notin 'pwsh', 'pwsh.exe', 'psmux', 'psmux.exe', 'node_repl', 'node_repl.exe' -or
            $agent.ProcessId -notmatch '^[1-9]\d*$') { return }
        $ancestor = (Get-Process -Id $PID -ErrorAction Stop).Parent
        $fromCodex = $false
        while ($ancestor -and $ancestor.Id -ne $agent.ProcessId) {
            if ($ancestor.ProcessName -eq 'codex') { $fromCodex = $true }
            $ancestor = $ancestor.Parent
        }
        if (-not $fromCodex -or -not $ancestor) { return }
    }
    $id = Get-PsmuxCodexSessionId -Record $EventData -Directory $agent.Directory
    if (-not $id) { return }

    $root = Join-Path $env:USERPROFILE '.psmux'
    if ((Get-Item -LiteralPath $root -Force -ErrorAction Stop).LinkType) { return }
    $state = Join-Path $root 'codex-session.json'
    if (-not $PSCmdlet.ShouldProcess($state, 'Enregistrer la conversation du volet agent')) { return }
    $record = [ordered]@{
        session_id = $id
        cwd = $agent.Directory
        updated_at = [DateTimeOffset]::UtcNow.ToString('o')
    }
    $temporary = Join-Path $root ([IO.Path]::GetRandomFileName())
    try {
        [IO.File]::WriteAllText($temporary, ($record | ConvertTo-Json))
        [IO.File]::Move($temporary, $state, $true)
    }
    finally { [IO.File]::Delete($temporary) }
}

if ($PSCmdlet.ParameterSetName -eq 'SessionStart') {
    if ($SaveCodexSession -and $env:PSMUX_SESSION -ceq 'codex' -and $env:TMUX_PANE -and
        [Console]::IsInputRedirected) {
        [Console]::InputEncoding = [Text.UTF8Encoding]::new($false)
        $eventData = [Console]::In.ReadToEnd() | ConvertFrom-Json -NoEnumerate -ErrorAction Stop
        Save-PsmuxCodexSession -EventData $eventData
    }
    return
}

function Get-PsmuxSavedCodexSessionId {
    [CmdletBinding()]
    [OutputType([string])]
    param([string] $Directory)

    $root = Join-Path $env:USERPROFILE '.psmux'
    $state = Join-Path $root 'codex-session.json'
    if (Test-Path -LiteralPath $state -PathType Leaf) {
        try {
            if (Get-Item -LiteralPath $root, $state -Force -ErrorAction Stop | Where-Object LinkType) {
                throw 'Lien de reprise non autorisé.'
            }
            $record = Get-Content -LiteralPath $state -Raw -ErrorAction Stop |
                ConvertFrom-Json -NoEnumerate -ErrorAction Stop
            if ($record.updated_at -and $record -isnot [array]) {
                Get-PsmuxCodexSessionId -Record $record -Directory $Directory
            }
        }
        catch { Write-Warning 'État de reprise Codex illisible.' }
    }
}

if ($PSCmdlet.ParameterSetName -eq 'Resume') {
    $id = Get-PsmuxSavedCodexSessionId -Directory $PWD.ProviderPath
    if ($id) {
        $PSNativeCommandUseErrorActionPreference = $false
        & $ResumeCodex resume $id
        if ($LASTEXITCODE -ne 1) { return }
        Write-Warning 'Échec de la reprise Codex. Ouverture du sélecteur.'
    }
    & $ResumeCodex resume
    return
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

function Start-PsmuxCodex {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [string] $ExecutablePath,
        [string] $AgentTarget,
        [string] $CodexExecutablePath,
        [string] $CaptureCommand,
        [switch] $Resume
    )

    if (-not $PSCmdlet.ShouldProcess($AgentTarget, 'Lancer Codex')) { return }
    if ($CaptureCommand) {
        $null = Invoke-PsmuxCommand -ExecutablePath $ExecutablePath -ArgumentList @(
            'pipe-pane', '-t', $AgentTarget, '-o', $CaptureCommand
        )
    }

    $literal = [Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent(
        $CodexExecutablePath
    )
    $launch = "& '$literal'"
    if ($Resume) {
        # L'UUID reste dans le volet agent, hors de la commande enregistrée par PSReadLine.
        $companion = [Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($PSCommandPath)
        $launch = "& '$companion' -ResumeCodex '$literal'"
    }
    $null = Invoke-PsmuxCommand -ExecutablePath $ExecutablePath -ArgumentList @(
        'send-keys', '-t', $AgentTarget, $launch, 'Enter'
    )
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

        Start-PsmuxCodex -ExecutablePath $Prerequisites.PsmuxExecutablePath -AgentTarget $agentTarget `
            -CodexExecutablePath $CodexExecutablePath -CaptureCommand $CaptureCommand
    }
    catch {
        $creationError = $_
        if ($created) {
            Invoke-PsmuxSessionCleanup -ExecutablePath $Prerequisites.PsmuxExecutablePath -Name 'codex'
        }
        throw $creationError
    }
}

function Restore-PsmuxSession {
    [CmdletBinding()]
    [OutputType([string])]
    param([string] $ExecutablePath)

    $list = Invoke-PsmuxCommand -ExecutablePath $ExecutablePath -AllowedExitCode @(0, 1) `
        -ArgumentList @('list-sessions', '-F', '#{session_name}')
    $output = ($list.Output -join "`n").Trim()
    if ($list.ExitCode -eq 1 -and $output -notmatch '^psmux: no server running on ') {
        throw "Impossible d'inventorier les sessions PSMux : $output"
    }
    if ($list.ExitCode -eq 0 -and $output) { return }

    $root = Join-Path $env:USERPROFILE '.psmux'
    $directory = Join-Path $root 'resurrect'
    $last = Join-Path $directory 'last'
    $restore = Join-Path $root 'plugins/psmux-resurrect/scripts/restore.ps1'
    if (-not (Test-Path -LiteralPath $last -PathType Leaf)) { return }
    try {
        if (-not (Test-Path -LiteralPath $restore -PathType Leaf -ErrorAction Stop)) {
            throw 'Le plugin psmux-resurrect est absent.'
        }
        $file = (Get-Content -LiteralPath $last -Raw -ErrorAction Stop).Trim()
        if ([IO.Path]::GetDirectoryName($file) -ne $directory -or
            [IO.Path]::GetFileName($file) -notmatch '^psmux_resurrect_\d{8}_\d{6}\.json$' -or
            (Get-Item -LiteralPath $file -Force -ErrorAction Stop).LinkType) {
            throw 'Fichier de sauvegarde Resurrect non valide.'
        }
        $save = Get-Content -LiteralPath $file -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        if ($save.version -ne 2 -or $save.sessions -isnot [array] -or -not $save.sessions.Count) {
            throw 'Format de sauvegarde Resurrect non pris en charge.'
        }
        foreach ($session in $save.sessions) {
            if ($session.name -isnot [string] -or $session.name -notmatch '^[^-\s:;][^:;\r\n]*$' -or
                $session.windows -isnot [array] -or -not $session.windows.Count) {
                throw 'Session Resurrect incomplète.'
            }
            foreach ($window in $session.windows) {
                if ($window.name -isnot [string] -or -not $window.name -or
                    $window.panes -isnot [array] -or -not $window.panes.Count) {
                    throw 'Fenêtre Resurrect incomplète.'
                }
                foreach ($pane in $window.panes) {
                    # Resurrect peut rejouer la commande enregistrée dans le shell.
                    if ($pane.command -isnot [string] -or $pane.command -notmatch '\A[\w. +()-]*\z') {
                        throw "Commande de volet non valide dans '$($session.name)'."
                    }
                    if ($pane.directory -isnot [string] -or -not [IO.Path]::IsPathFullyQualified($pane.directory) -or
                        -not (Test-Path -LiteralPath $pane.directory -PathType Container -ErrorAction Stop)) {
                        throw "Répertoire de volet indisponible dans '$($session.name)' : '$($pane.directory)'."
                    }
                }
            }
        }

        # Le plugin utilise exit et modifie son environnement. L'isoler du profil appelant.
        $null = & (Get-Process -Id $PID -ErrorAction Stop).Path -NoProfile -NonInteractive -File $restore
        if ($LASTEXITCODE -ne 0) { throw "Échec de restore.ps1 (code $LASTEXITCODE)." }

        # Le plugin peut terminer avec le code 0 après une restauration partielle.
        $format = '#{window_name}|#{pane_id}|#{window_width}x#{window_height}|#{pane_top}|' +
            '#{pane_height}|#{session_attached}|#{window_zoomed_flag}|#{window_index}'
        foreach ($session in $save.sessions) {
            $panes = Invoke-PsmuxCommand -ExecutablePath $ExecutablePath -ArgumentList @(
                'list-panes', '-s', '-t', $session.name, '-F', $format
            )
            $actual = @($panes.Output | ConvertFrom-Csv -Delimiter '|' -Header @(
                'Window', 'Id', 'Size', 'Top', 'Height', 'Attached', 'Zoomed', 'Index'
            ))
            $expected = foreach ($window in $session.windows) {
                foreach ($pane in $window.panes) { $window.name }
            }
            if (Compare-Object -ReferenceObject @($expected) -DifferenceObject @($actual.Window)) {
                throw "Restauration incomplète de '$($session.name)'."
            }
            # PSMux 3.4.0 peut retirer une ligne au volet supérieur lors de select-layout.
            foreach ($window in $session.windows) {
                if ($window.panes.Count -ne 2 -or $window.zoomed -or
                    $window.layout -notmatch '^[\da-f]{4},(\d+x\d+),0,0\[\d+x(\d+),0,0,') { continue }
                $size = $Matches[1]
                $height = [int] $Matches[2]
                $pair = @($actual | Where-Object Window -EQ $window.name)
                $top = $pair[0]
                if ($pair.Count -eq 2 -and $top.Size -eq $size -and $top.Top -eq '0' -and
                    $top.Attached -eq '0' -and $top.Zoomed -eq '0' -and [int] $top.Height -eq ($height - 1)) {
                    $target = "$($session.name):$($top.Index).$($top.Id)"
                    $null = Invoke-PsmuxCommand -ExecutablePath $ExecutablePath -ArgumentList @(
                        'resize-pane', '-t', $target, '-D', '1'
                    )
                }
            }
        }
        $codex = $save.sessions | Where-Object name -EQ 'codex'
        $agent = $codex.windows | Where-Object name -EQ 'agent'
        $saved = @($agent.panes | Where-Object title -EQ 'agent: codex')
        if ($saved.Count -ne 1) { return }
        if ($saved[0].command -in 'codex', 'codex.exe') { return $saved[0].directory }
        # Après redémarrage, la filiation de node_repl n'est plus vérifiable.
        if ($saved[0].command -in 'node_repl', 'node_repl.exe' -and
            (Get-PsmuxSavedCodexSessionId -Directory $saved[0].directory)) {
            return $saved[0].directory
        }
    }
    catch {
        Write-Warning "Restauration PSMux ignorée ou incomplète : $($_.Exception.Message)"
    }
}

function Resume-PsmuxCodex {
    [CmdletBinding()]
    param(
        [string] $ExecutablePath,
        [string] $Directory,
        [string] $CaptureCommand
    )

    $codex = Get-PsmuxInitApplicationPath -Name 'codex' -MissingMessage 'Codex est introuvable dans PATH.'
    $agent = Get-PsmuxCodexAgent -ExecutablePath $ExecutablePath
    if (-not $agent.Available -or $agent.Command -notin 'pwsh', 'pwsh.exe' -or $agent.Directory -ne $Directory) {
        throw 'Volet agent absent, ambigu, occupé ou dans un autre répertoire.'
    }
    $target = "codex:agent.$($agent.Id)"
    $screen = Invoke-PsmuxCommand -ExecutablePath $ExecutablePath -ArgumentList @(
        'capture-pane', '-t', $target, '-p', '-J'
    )
    $lastLine = $screen.Output | Where-Object { $_.Trim() } | Select-Object -Last 1
    if ($lastLine -notmatch '^(?:PS )?(?:[A-Za-z]:[\\/]|~|\\\\)[^>]*>\s*$') {
        throw 'Invite PowerShell libre non confirmée.'
    }
    Start-PsmuxCodex -ExecutablePath $ExecutablePath -AgentTarget $target -CodexExecutablePath $codex `
        -CaptureCommand $CaptureCommand -Resume
}

function Invoke-PsmuxInitialization {
    [CmdletBinding()]
    param(
        [string] $MainToolsPath,

        [string] $CodexWorkspacePath,

        [string] $GDrivePath,

        [ValidateScript({ $_ -is [bool] })]
        [object] $EnableSessionRestore = $false,

        [ValidateScript({ $_ -is [bool] })]
        [object] $EnableCodexResume = $false,

        [ValidateScript({ $_ -is [bool] })]
        [object] $EnableCodexCapture = $false,

        [string] $LogDirectory = $env:TEMP
    )

    $psmuxExecutablePath = Get-PsmuxInitApplicationPath `
        -Name 'psmux' `
        -MissingMessage 'psmux est introuvable dans PATH. Installez-le avec : winget install --id marlocarlo.psmux --exact'
    $hasWorkspacePaths = $MainToolsPath -or $CodexWorkspacePath -or $GDrivePath
    $mutex = $null
    $locked = $false
    $agentDirectory = $null
    try {
        if ($EnableSessionRestore -and $hasWorkspacePaths) {
            $mutex = [Threading.Mutex]::new($false, "Local\powershell-profile-psmux-$([Environment]::UserName)")
            try { $locked = $mutex.WaitOne([TimeSpan]::FromMinutes(1)) }
            catch [Threading.AbandonedMutexException] { $locked = $true }
            if (-not $locked) { throw 'Une autre console initialise encore PSMux.' }
            $agentDirectory = Restore-PsmuxSession -ExecutablePath $psmuxExecutablePath
        }

        $mainExists = Test-PsmuxSession -ExecutablePath $psmuxExecutablePath -Name 'main'
        $codexExists = Test-PsmuxSession -ExecutablePath $psmuxExecutablePath -Name 'codex'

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

        if ($EnableCodexResume -and $codexExists -and $agentDirectory) {
            try {
                $captureCommand = $null
                if ($EnableCodexCapture) {
                    $captureCommand = Get-PsmuxCaptureCommand -CompanionPath $PSCommandPath -LogDirectory $LogDirectory
                    Invoke-PsmuxCapture -LogDirectory $LogDirectory -ErrorAction Stop
                }
                Resume-PsmuxCodex -ExecutablePath $psmuxExecutablePath -Directory $agentDirectory `
                    -CaptureCommand $captureCommand
            }
            catch { Write-Warning "Reprise de Codex ignorée : $($_.Exception.Message)" }
        }

        if ($hasWorkspacePaths -and (-not $EnableSessionRestore -or -not $mainExists)) {
            $null = Invoke-PsmuxCommand `
                -ExecutablePath $psmuxExecutablePath `
                -ArgumentList @('select-window', '-t', 'main:git')
        }
    }
    finally {
        if ($locked) { $mutex.ReleaseMutex() }
        if ($mutex) { $mutex.Dispose() }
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
