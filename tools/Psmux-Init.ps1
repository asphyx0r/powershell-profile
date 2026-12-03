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

[CmdletBinding()]
param([hashtable] $Workspace = @{})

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
        [ValidateNotNullOrEmpty()]
        [string] $MainToolsPath,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $CodexWorkspacePath,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $GDrivePath,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $LogDirectory
    )

    $null = Get-PsmuxInitApplicationPath `
        -Name 'codex' `
        -MissingMessage 'Codex est introuvable dans PATH. Aucune session Codex ne sera créée.'

    $directories = [ordered]@{
        MainToolsPath      = $MainToolsPath
        CodexWorkspacePath = $CodexWorkspacePath
        GDrivePath         = $GDrivePath
        LogDirectory       = $LogDirectory
    }

    foreach ($entry in $directories.GetEnumerator()) {
        if ([string]::IsNullOrWhiteSpace([string] $entry.Value)) {
            throw "Le chemin '$($entry.Key)' est vide."
        }
        if (-not (Test-Path -LiteralPath $entry.Value -PathType Container)) {
            throw "Le répertoire '$($entry.Value)' requis par '$($entry.Key)' n'existe pas."
        }
    }

    $resolvedMainToolsPath = (Resolve-Path -LiteralPath $MainToolsPath -ErrorAction Stop).ProviderPath
    $resolvedCodexWorkspacePath = (Resolve-Path -LiteralPath $CodexWorkspacePath -ErrorAction Stop).ProviderPath
    $resolvedGDrivePath = (Resolve-Path -LiteralPath $GDrivePath -ErrorAction Stop).ProviderPath
    $resolvedLogDirectory = (Resolve-Path -LiteralPath $LogDirectory -ErrorAction Stop).ProviderPath

    # Vérifier l'écriture du répertoire de journal sans conserver de fichier de test.
    $probePath = Join-Path $resolvedLogDirectory ('.psmux-init-write-{0}.tmp' -f [guid]::NewGuid().ToString('N'))
    $probeStream = $null
    try {
        $probeStream = [System.IO.File]::Open(
            $probePath,
            [System.IO.FileMode]::CreateNew,
            [System.IO.FileAccess]::Write,
            [System.IO.FileShare]::None
        )
    }
    catch {
        throw "Le répertoire de journal '$resolvedLogDirectory' n'est pas accessible en écriture : $($_.Exception.Message)"
    }
    finally {
        if ($null -ne $probeStream) { $probeStream.Dispose() }
        if ([System.IO.File]::Exists($probePath)) { [System.IO.File]::Delete($probePath) }
    }

    return [pscustomobject]@{
        PsmuxExecutablePath = $psmuxExecutablePath
        MainToolsPath       = $resolvedMainToolsPath
        CodexWorkspacePath  = $resolvedCodexWorkspacePath
        GDrivePath          = $resolvedGDrivePath
        LogPath             = Join-Path $resolvedLogDirectory 'codex.log'
    }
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

function Invoke-PsmuxCodexSessionSetup {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [pscustomobject] $Prerequisites
    )

    $logStream = [System.IO.File]::Open(
        $Prerequisites.LogPath, [System.IO.FileMode]::Append,
        [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite
    )
    $logStream.Dispose()

    $created = $false
    try {
        $agentResult = Invoke-PsmuxCommand `
            -ExecutablePath $Prerequisites.PsmuxExecutablePath `
            -ArgumentList @(
                'new-session', '-d', '-P', '-s', 'codex', '-n', 'agent',
                '-x', '160', '-y', '45', '-c', $Prerequisites.CodexWorkspacePath,
                '-F', '#{pane_id}'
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

        $escapedLogPath = $Prerequisites.LogPath.Replace('"', '\"')
        $pipeCommand = 'cat >> "{0}"' -f $escapedLogPath
        $null = Invoke-PsmuxCommand `
            -ExecutablePath $Prerequisites.PsmuxExecutablePath `
            -ArgumentList @('pipe-pane', '-t', $agentTarget, '-o', $pipeCommand)

        # Le binaire a été résolu avant toute mutation ; le nom reste portable entre shells de pane.
        $null = Invoke-PsmuxCommand `
            -ExecutablePath $Prerequisites.PsmuxExecutablePath `
            -ArgumentList @('send-keys', '-t', $agentTarget, 'codex', 'Enter')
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
        [ValidateNotNullOrEmpty()]
        [string] $MainToolsPath,

        [ValidateNotNullOrEmpty()]
        [string] $CodexWorkspacePath,

        [ValidateNotNullOrEmpty()]
        [string] $GDrivePath,

        [ValidateNotNullOrEmpty()]
        [string] $LogDirectory = $env:TEMP
    )

    $psmuxExecutablePath = Get-PsmuxInitApplicationPath `
        -Name 'psmux' `
        -MissingMessage 'psmux est introuvable dans PATH. Installez-le avec : winget install --id marlocarlo.psmux --exact'
    $mainExists = Test-PsmuxSession -ExecutablePath $psmuxExecutablePath -Name 'main'
    $codexExists = Test-PsmuxSession -ExecutablePath $psmuxExecutablePath -Name 'codex'

    if (-not $mainExists -or -not $codexExists) {
        $prerequisites = Get-PsmuxInitContext `
            -PsmuxExecutablePath $psmuxExecutablePath `
            -MainToolsPath $MainToolsPath `
            -CodexWorkspacePath $CodexWorkspacePath `
            -GDrivePath $GDrivePath `
            -LogDirectory $LogDirectory

        if (-not $mainExists) {
            Invoke-PsmuxMainSessionSetup -Prerequisites $prerequisites
        }
        if (-not $codexExists) {
            Invoke-PsmuxCodexSessionSetup -Prerequisites $prerequisites
        }
    }

    $null = Invoke-PsmuxCommand `
        -ExecutablePath $psmuxExecutablePath `
        -ArgumentList @('select-window', '-t', 'main:git')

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
