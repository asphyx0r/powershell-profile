param(
    [string] $PsmuxInitPath = (Join-Path (Split-Path $PSScriptRoot -Parent) 'tools/Initialize-PsmuxWorkspace.ps1')
)

if (-not (Test-Path -LiteralPath $PsmuxInitPath -PathType Leaf)) {
    throw "Le compagnon PSMux à tester est introuvable : '$PsmuxInitPath'."
}

BeforeAll {
    $script:PsmuxInitPathUnderTest = (Resolve-Path -LiteralPath $PsmuxInitPath -ErrorAction Stop).ProviderPath
    $script:PsmuxInitSource = Get-Content -LiteralPath $script:PsmuxInitPathUnderTest -Raw
    $tokens = $null
    $parseErrors = $null
    $script:PsmuxInitAst = [System.Management.Automation.Language.Parser]::ParseFile(
        $script:PsmuxInitPathUnderTest, [ref] $tokens, [ref] $parseErrors
    )
    if ($parseErrors.Count -gt 0) { throw "psmux-init contient $($parseErrors.Count) erreur(s) de syntaxe." }

    # Charger uniquement les fonctions pour tester la logique sans exécuter l'entry point.
    $definitions = $script:PsmuxInitAst.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst]
    }, $false)
    foreach ($definition in $definitions) {
        Set-Item -LiteralPath ('Function:{0}' -f $definition.Name) -Value $definition.Body.GetScriptBlock()
    }

    $script:PwshExecutable = (Get-Process -Id $PID).Path
}

Describe 'Garde non interactif psmux-init' {
    It 'applique les cas communs de démarrage interactif au compagnon déployé seul' {
        $companionCopy = Join-Path $TestDrive 'Initialize-PsmuxWorkspace.ps1'
        Copy-Item -LiteralPath $script:PsmuxInitPathUnderTest -Destination $companionCopy
        $probe = Join-Path $PSScriptRoot 'Invoke-InteractiveStartupProbe.ps1'
        $output = & $script:PwshExecutable -NoProfile -NonInteractive -File $probe `
            -Path $companionCopy -GuardName Test-PsmuxInitInteractiveSession 2>&1
        $LASTEXITCODE | Should -Be 0 -Because "le banc de démarrage doit réussir ($output)"
    }

    It 'quitte silencieusement avec -NonInteractive avant tout effet de bord' {
        $output = @(& $script:PwshExecutable -NoProfile -NonInteractive -File $script:PsmuxInitPathUnderTest 2>&1)
        $LASTEXITCODE | Should -Be 0
        $output.Count | Should -Be 0
    }

    It 'refuse explicitement une session déjà hébergée dans psmux' {
        $script:PsmuxInitSource | Should -Match '(?m)^if \(-not \(Test-PsmuxInitInteractiveSession\) -or \$env:TMUX\) \{'
    }

    It 'ne place aucune commande psmux avant le garde fail-fast' {
        $guardOffset = $script:PsmuxInitSource.IndexOf('if (-not (Test-PsmuxInitInteractiveSession) -or $env:TMUX)')
        $startOffset = $script:PsmuxInitSource.IndexOf('Invoke-PsmuxInitialization')
        $guardOffset | Should -BeGreaterThan -1
        $startOffset | Should -BeGreaterThan $guardOffset
    }
}

Describe 'Exécution native psmux centralisée' {
    It 'accepte un code de sortie autorisé avec le chemin exécutable fourni' {
        $result = Invoke-PsmuxCommand -ExecutablePath $script:PwshExecutable -ArgumentList @(
            '-NoProfile', '-NonInteractive', '-Command', 'exit 0'
        )
        $result.ExitCode | Should -Be 0
    }

    It 'signale un code de sortie natif inattendu' {
        {
            Invoke-PsmuxCommand -ExecutablePath $script:PwshExecutable -ArgumentList @(
                '-NoProfile', '-NonInteractive', '-Command', 'exit 7'
            )
        } | Should -Throw '*code 7*'
    }
}

Describe 'Détection des sessions psmux' -Tag 'PrePush' {
    BeforeEach {
        $script:SessionExitCode = 0
        Mock Invoke-PsmuxCommand {
            [pscustomobject]@{ ExitCode = $script:SessionExitCode; Output = @() }
        }
    }

    It 'retourne true uniquement pour le code 0' {
        $script:SessionExitCode = 0
        Test-PsmuxSession -ExecutablePath 'C:\resolved\psmux.exe' -Name 'main' | Should -BeTrue
    }

    It 'retourne false uniquement pour le code 1' {
        $script:SessionExitCode = 1
        Test-PsmuxSession -ExecutablePath 'C:\resolved\psmux.exe' -Name 'main' | Should -BeFalse
    }

    It 'refuse tout autre code même si la primitive native est simulée' {
        $script:SessionExitCode = 2
        { Test-PsmuxSession -ExecutablePath 'C:\resolved\psmux.exe' -Name 'main' } |
            Should -Throw '*inattendu*'
    }
}

Describe 'Validation des prérequis avant mutation' -Tag 'PrePush' {
    BeforeEach {
        Mock Get-PsmuxInitApplicationPath {
            if ($Name -eq 'psmux') { return 'C:\resolved\psmux.exe' }
            if ($Name -eq 'codex') { return 'C:\resolved\codex.exe' }
            throw "Application inattendue : $Name"
        }
        Mock Test-PsmuxSession { $false }
        Mock Invoke-PsmuxCommand { throw 'Aucune mutation psmux attendue' }
    }

    It 'refuse un répertoire obligatoire absent avant toute mutation psmux' {
        Mock Test-Path {
            return $LiteralPath -ne 'C:\missing-tools'
        }

        {
            Invoke-PsmuxInitialization `
                -MainToolsPath 'C:\missing-tools' `
                -CodexWorkspacePath 'C:\Example\Workspace' `
                -GDrivePath 'D:\Example' `
                -LogDirectory 'C:\Temp'
        } | Should -Throw '*missing-tools*'

        Should -Invoke Invoke-PsmuxCommand -Times 0 -Exactly
    }

    It 'exige le binaire codex avant toute création lorsque les deux sessions manquent' {
        Mock Get-PsmuxInitApplicationPath { throw $MissingMessage } -ParameterFilter { $Name -eq 'codex' }
        $paths = @{ MainToolsPath = $TestDrive; CodexWorkspacePath = $TestDrive; GDrivePath = $TestDrive }
        { Invoke-PsmuxInitialization @paths } | Should -Throw '*Codex*PATH*'
        Should -Invoke Invoke-PsmuxCommand -Times 0 -Exactly
    }

    It 'vérifie les seuls prérequis consommés (main existante = <MainExists>, codex existante = <CodexExists>)' -ForEach @(
        @{ MainExists = $false; CodexExists = $false }
        @{ MainExists = $false; CodexExists = $true }
        @{ MainExists = $true; CodexExists = $false }
        @{ MainExists = $true; CodexExists = $true }
    ) {
        $script:ExistingSessions = @{ main = $MainExists; codex = $CodexExists }
        Mock Test-PsmuxSession { $script:ExistingSessions[$Name] }
        if ($CodexExists) {
            Mock Get-PsmuxInitApplicationPath { throw $MissingMessage } -ParameterFilter { $Name -eq 'codex' }
        }
        Mock Invoke-PsmuxCommand { [pscustomobject]@{ ExitCode = 0; Output = @('%1') } }
        $paths = @{}
        if (-not $MainExists) {
            $paths.MainToolsPath = $TestDrive
            $paths.GDrivePath = $TestDrive
        }
        if (-not $MainExists -or -not $CodexExists) { $paths.CodexWorkspacePath = $TestDrive }
        if ($CodexExists) {
            $paths.EnableCodexCapture = $true
            $paths.LogDirectory = Join-Path $TestDrive 'journal-absent'
        }

        Invoke-PsmuxInitialization @paths

        Should -Invoke Get-PsmuxInitApplicationPath -Times ([int](-not $CodexExists)) -Exactly -ParameterFilter {
            $Name -eq 'codex'
        }
        Should -Invoke Invoke-PsmuxCommand -Times ([int](-not $MainExists)) -Exactly -ParameterFilter {
            $ArgumentList[0] -eq 'new-session' -and $ArgumentList -contains 'main'
        }
        Should -Invoke Invoke-PsmuxCommand -Times ([int](-not $CodexExists)) -Exactly -ParameterFilter {
            $ArgumentList[0] -eq 'new-session' -and $ArgumentList -contains 'codex'
        }
        Should -Invoke Invoke-PsmuxCommand -Times ([int](-not $MainExists)) -Exactly -ParameterFilter {
            $ArgumentList[0] -eq 'split-window' -and $ArgumentList -contains 'main:git'
        }
        Should -Invoke Invoke-PsmuxCommand -Times ([int](-not $CodexExists)) -Exactly -ParameterFilter {
            $ArgumentList[0] -eq 'send-keys'
        }
        Should -Invoke Invoke-PsmuxCommand -Times 0 -Exactly -ParameterFilter { $ArgumentList[0] -eq 'kill-session' }
        Should -Invoke Invoke-PsmuxCommand -Times 1 -Exactly -ParameterFilter {
            $Interactive -and ($ArgumentList -join ' ') -eq 'attach -t main'
        }
    }

    It 'lance le Codex résolu lorsque le PATH du panneau désigne une autre copie' {
        $script:SelectedCodex = Join-Path $TestDrive "outil d'équipe.ps1"
        Set-Content -LiteralPath $script:SelectedCodex -Value "'chemin résolu'"
        Set-Content -LiteralPath (Join-Path $TestDrive 'codex.ps1') -Value "'autre chemin'"
        Mock Get-PsmuxInitApplicationPath { $script:SelectedCodex } -ParameterFilter { $Name -eq 'codex' }
        Mock Test-PsmuxSession { $Name -eq 'main' }
        Mock Invoke-PsmuxCommand {
            if ($ArgumentList[0] -eq 'new-session') {
                $script:PaneExecutable = $ArgumentList[[array]::IndexOf($ArgumentList, '--') + 1]
            }
            if ($ArgumentList[0] -eq 'send-keys') { $script:PaneLaunch = $ArgumentList[3] }
            [pscustomobject]@{ ExitCode = 0; Output = @('%1') }
        }
        Invoke-PsmuxInitialization -CodexWorkspacePath $TestDrive
        $savedPath = $env:PATH
        try {
            $env:PATH = $TestDrive
            (Get-Command -Name codex.ps1 -CommandType ExternalScript | Select-Object -First 1).Path |
                Should -Be (Join-Path $TestDrive 'codex.ps1')
            $script:PaneExecutable | Should -Be (Get-Process -Id $PID).Path
            & $script:PaneExecutable -NoProfile -Command $script:PaneLaunch | Should -Be 'chemin résolu'
        }
        finally { $env:PATH = $savedPath }
    }

    It 'refuse un chemin de capture impropre avant de créer main ou codex' {
        $paths = @{ MainToolsPath = $TestDrive; CodexWorkspacePath = $TestDrive; GDrivePath = $TestDrive }
        { Invoke-PsmuxInitialization @paths -EnableCodexCapture $true -LogDirectory '..\journal' } |
            Should -Throw '*LogDirectory*'
        Should -Invoke Invoke-PsmuxCommand -Times 0 -Exactly
    }

    It 'accepte uniquement un booléen explicite pour activer la capture' {
        { Invoke-PsmuxInitialization -EnableCodexCapture 'false' } | Should -Throw
        { Invoke-PsmuxInitialization -EnableCodexCapture 1 } | Should -Throw
        Should -Invoke Invoke-PsmuxCommand -Times 0 -Exactly
    }
}

Describe 'Orchestration psmux robuste' {
    BeforeEach {
        $script:Prerequisites = [pscustomobject]@{
            PsmuxExecutablePath = 'C:\resolved\psmux.exe'
            MainToolsPath = 'C:\Example\Tools'
            CodexWorkspacePath = 'C:\Example\Workspace'
            GDrivePath = 'D:\Example'
        }
        $script:WorkspacePaths = @{
            MainToolsPath = $script:Prerequisites.MainToolsPath
            CodexWorkspacePath = $script:Prerequisites.CodexWorkspacePath
            GDrivePath = $script:Prerequisites.GDrivePath
        }
        Mock Get-PsmuxInitApplicationPath { $script:Prerequisites.PsmuxExecutablePath }
        Mock Get-PsmuxInitContext { $script:Prerequisites }
    }

    It 'traite le workspace sans réglages (main <Main>, codex <Codex>)' -ForEach @(
        @{ Main = $true; Codex = $true; WarningPattern = $null }
        @{ Main = $true; Codex = $false; WarningPattern = 'codex' }
        @{ Main = $false; Codex = $true; WarningPattern = 'main.+Microsoft\.PowerShell_profile\.local\.ps1' }
        @{ Main = $false; Codex = $false; WarningPattern = 'main.+Microsoft\.PowerShell_profile\.local\.ps1' }
    ) {
        $script:ExistingSessions = @{ main = $Main; codex = $Codex }
        Mock Test-PsmuxSession { $script:ExistingSessions[$Name] }
        Mock Invoke-PsmuxCommand { throw "Commande inattendue : $ArgumentList" }
        Mock Invoke-PsmuxCommand {} -ParameterFilter {
            $ExecutablePath -eq 'C:\resolved\psmux.exe' -and $Interactive -and ($ArgumentList -join ' ') -eq 'attach -t main'
        }
        Invoke-PsmuxInitialization -WarningVariable warnings
        if ($WarningPattern) {
            @($warnings) | Should -HaveCount 1
            $warnings[0].Message | Should -Match $WarningPattern
        }
        else { $warnings | Should -BeNullOrEmpty }
        Should -Invoke Invoke-PsmuxCommand -Times ([int]$Main) -Exactly
        Should -Invoke Get-PsmuxInitContext -Times 0 -Exactly
        Should -Invoke Get-PsmuxInitApplicationPath -Times 0 -Exactly -ParameterFilter { $Name -eq 'codex' }
        Should -Invoke Get-PsmuxInitApplicationPath -Times 1 -Exactly -ParameterFilter { $Name -eq 'psmux' }
    }

    It 'utilise exclusivement le chemin psmux résolu lorsque les sessions existent déjà' {
        Mock Test-PsmuxSession { $true }
        Mock Get-PsmuxInitContext { throw 'Les répertoires de création sont indisponibles' }
        Mock Invoke-PsmuxCommand {
            [pscustomobject]@{ ExitCode = 0; Output = @() }
        }

        Invoke-PsmuxInitialization @script:WorkspacePaths

        Should -Invoke Invoke-PsmuxCommand -Times 2 -Exactly -ParameterFilter {
            $ExecutablePath -eq 'C:\resolved\psmux.exe'
        }
        Should -Invoke Invoke-PsmuxCommand -Times 0 -Exactly -ParameterFilter {
            $ArgumentList[0] -eq 'kill-session'
        }
    }

    It 'supprime uniquement main créé par cette invocation si sa construction échoue' {
        Mock Test-PsmuxSession { $false }
        Mock Invoke-PsmuxCommand {
            if ($ArgumentList[0] -eq 'new-session' -and $ArgumentList -contains 'main') {
                return [pscustomobject]@{ ExitCode = 0; Output = @() }
            }
            if ($ArgumentList[0] -eq 'split-window') {
                throw 'échec split simulé'
            }
            return [pscustomobject]@{ ExitCode = 0; Output = @() }
        }

        { Invoke-PsmuxInitialization @script:WorkspacePaths } | Should -Throw '*split simulé*'

        Should -Invoke Invoke-PsmuxCommand -Times 1 -Exactly -ParameterFilter {
            $ArgumentList[0] -eq 'kill-session' -and $ArgumentList -contains 'main'
        }
        Should -Invoke Invoke-PsmuxCommand -Times 0 -Exactly -ParameterFilter {
            $ArgumentList[0] -eq 'kill-session' -and $ArgumentList -contains 'codex'
        }
    }

    It 'valide le pane ID et nettoie codex si la création retourne un identifiant invalide' {
        $legacyLog = Join-Path $TestDrive 'codex.log'
        Set-Content -LiteralPath $legacyLog -Value 'journal déjà présent'
        Mock Test-PsmuxSession {
            return $Name -eq 'main'
        }
        Mock Invoke-PsmuxCommand {
            if ($ArgumentList[0] -eq 'new-session' -and $ArgumentList -contains 'codex') {
                return [pscustomobject]@{ ExitCode = 0; Output = @('identifiant-invalide') }
            }
            return [pscustomobject]@{ ExitCode = 0; Output = @() }
        }

        { Invoke-PsmuxInitialization @script:WorkspacePaths } | Should -Throw '*Identifiant de pane*'

        Should -Invoke Invoke-PsmuxCommand -Times 1 -Exactly -ParameterFilter {
            $ArgumentList[0] -eq 'kill-session' -and $ArgumentList -contains 'codex'
        }
        Get-Content -LiteralPath $legacyLog | Should -Be 'journal déjà présent'
    }

    It 'crée codex avec la capture <Mode>' -ForEach @(
        @{ Mode = 'absente'; Options = @{}; Count = 0 }
        @{ Mode = 'désactivée'; Options = @{ EnableCodexCapture = $false }; Count = 0 }
        @{ Mode = 'activée'; Options = @{ EnableCodexCapture = $true }; Count = 1 }
    ) {
        $logDirectory = Join-Path $TestDrive "répertoire avec espaces $Mode"
        $null = New-Item -ItemType Directory -Path $logDirectory
        $script:ExpectedPipeCommand = Get-PsmuxCaptureCommand -CompanionPath $script:PsmuxInitPathUnderTest -LogDirectory $logDirectory
        Mock Invoke-PsmuxCapture {}
        Mock Test-PsmuxSession {
            return $Name -eq 'main'
        }
        Mock Invoke-PsmuxCommand {
            if ($ArgumentList[0] -eq 'new-session' -and $ArgumentList -contains 'codex') {
                return [pscustomobject]@{ ExitCode = 0; Output = @('%1') }
            }
            if ($ArgumentList[0] -eq 'split-window') {
                return [pscustomobject]@{ ExitCode = 0; Output = @('%2') }
            }
            return [pscustomobject]@{ ExitCode = 0; Output = @() }
        }

        Invoke-PsmuxInitialization @script:WorkspacePaths @Options -LogDirectory $logDirectory

        Should -Invoke Invoke-PsmuxCapture -Times $Count -Exactly
        Should -Invoke Invoke-PsmuxCommand -Times $Count -Exactly -ParameterFilter { $ArgumentList[0] -eq 'pipe-pane' }
        Should -Invoke Invoke-PsmuxCommand -Times $Count -Exactly -ParameterFilter {
            $ArgumentList[0] -eq 'pipe-pane' -and $ArgumentList[-1] -ceq $script:ExpectedPipeCommand
        }
        @(Get-ChildItem -LiteralPath $logDirectory -Force).Count | Should -Be 0
    }
}

Describe 'Restauration à froid de PSMux' {
    BeforeEach {
        $script:OriginalUserProfile = $env:USERPROFILE
        $env:USERPROFILE = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:Options = @{
            MainToolsPath = $TestDrive
            CodexWorkspacePath = $TestDrive
            GDrivePath = $TestDrive
            EnableSessionRestore = $true
            EnableCodexResume = $true
        }
        $script:Marker = Join-Path $env:USERPROFILE 'restored'
        $script:Restore = Join-Path $env:USERPROFILE '.psmux/plugins/psmux-resurrect/scripts/restore.ps1'
        $script:Last = Join-Path $env:USERPROFILE '.psmux/resurrect/last'
        $script:Save = Join-Path $env:USERPROFILE '.psmux/resurrect/psmux_resurrect_20261231_013953.json'
        $null = New-Item -ItemType Directory -Path (Split-Path $script:Restore), (Split-Path $script:Last) -Force
        $plugin = 'Set-Content -LiteralPath "$env:USERPROFILE/restored" -Value ok'
        Set-Content -LiteralPath $script:Restore -Value $plugin
        Set-Content -LiteralPath $script:Last -Value $script:Save
        $agent = @{ title = 'agent: codex'; command = 'codex'; directory = $TestDrive }
        $shell = @{ title = 'shell'; command = 'pwsh'; directory = $TestDrive }
        $script:Snapshot = @{ version = 2; sessions = @(
            @{ name = 'codex'; windows = @(@{ name = 'agent'; panes = @($agent, $shell) }) }
            @{ name = 'main'; windows = @(@{ name = 'gdrive'; panes = @($shell) }) }
            @{ name = 'extra'; windows = @(@{ name = 'work'; panes = @($shell) }) }
        ) }
        $script:Snapshot | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $script:Save
        $script:Running = @()
        $script:Agent = "codex|agent|%7|agent: codex|pwsh|0|0|0|0|$TestDrive|42"
        $script:Prompt = "PS $TestDrive>"
        Mock Get-PsmuxInitApplicationPath { "C:\resolved\$Name.exe" }
        Mock Test-PsmuxSession {
            $Name -in $script:Running -or ((Test-Path -LiteralPath $script:Marker) -and
                $Name -in $script:Snapshot.sessions.name)
        }
        Mock Invoke-PsmuxCommand {
            $lines = switch ($ArgumentList[0]) {
                'list-sessions' { $script:Running }
                'list-panes' {
                    if ($ArgumentList -contains 'codex:agent') { $script:Agent }
                    elseif ($ArgumentList -contains 'codex') { 'agent'; 'agent' }
                    elseif ($ArgumentList -contains 'main') { 'gdrive' }
                    else { 'work' }
                }
                'capture-pane' { $script:Prompt }
                'new-session' { '%1' }
                'split-window' { '%2' }
                'kill-session' { throw 'Aucune suppression attendue' }
            }
            [pscustomobject]@{ ExitCode = 0; Output = @($lines) }
        }
    }

    AfterEach {
        $env:USERPROFILE = $script:OriginalUserProfile
    }

    It 'refuse les valeurs non booléennes avant toute opération' {
        { Invoke-PsmuxInitialization -EnableSessionRestore 'false' } | Should -Throw
        { Invoke-PsmuxInitialization -EnableCodexResume 1 } | Should -Throw
        Should -Invoke Invoke-PsmuxCommand -Times 0 -Exactly
    }

    It 'refuse un inventaire en erreur avant toute création' {
        Mock Invoke-PsmuxCommand {
            [pscustomobject]@{ ExitCode = 1; Output = @('Access denied') }
        } -ParameterFilter { $ArgumentList[0] -eq 'list-sessions' }
        { Invoke-PsmuxInitialization @script:Options } | Should -Throw '*inventorier*'
        $script:Marker | Should -Not -Exist
        Should -Invoke Test-PsmuxSession -Times 0 -Exactly
    }

    It 'restaure toutes les sessions et délègue une seule reprise au volet agent sans exposer son UUID' {
        Mock Invoke-PsmuxCommand {
            [pscustomobject]@{ ExitCode = 1; Output = @('psmux: no server running on test') }
        } -ParameterFilter { $ArgumentList[0] -eq 'list-sessions' }
        $script:ExpectedLaunch = "& '$script:PsmuxInitPathUnderTest' -ResumeCodex 'C:\resolved\codex.exe'"
        Invoke-PsmuxInitialization @script:Options
        $script:Marker | Should -Exist
        Should -Invoke Invoke-PsmuxCommand -Times 1 -Exactly -ParameterFilter {
            $ArgumentList[0] -eq 'list-panes' -and $ArgumentList -contains 'extra'
        }
        Should -Invoke Invoke-PsmuxCommand -Times 0 -Exactly -ParameterFilter {
            $ArgumentList[0] -in 'new-session', 'select-window', 'pipe-pane', 'kill-session'
        }
        Should -Invoke Invoke-PsmuxCommand -Times 1 -Exactly -ParameterFilter {
            $ArgumentList[0] -eq 'send-keys' -and $ArgumentList[2] -eq 'codex:agent.%7' -and
                $ArgumentList[3] -eq $script:ExpectedLaunch -and $ArgumentList[4] -eq 'Enter'
        }
        Should -Invoke Invoke-PsmuxCommand -Times 1 -Exactly -ParameterFilter {
            $Interactive -and ($ArgumentList -join ' ') -eq 'attach -t main'
        }
    }

    It 'ne reprend node_repl que pour une association Codex du même dossier (<Case>)' -ForEach @(
        @{ Case = 'valide'; Count = 1 }
        @{ Case = 'absente'; Count = 0 }
        @{ Case = 'autre dossier'; Count = 0 }
    ) {
        $script:Snapshot.sessions[0].windows[0].panes[0].command = 'node_repl'
        $script:Snapshot | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $script:Save
        if ($Case -ne 'absente') {
            $record = @{
                session_id = [guid]::NewGuid().ToString()
                cwd = if ($Case -eq 'valide') { $TestDrive } else { $env:USERPROFILE }
                updated_at = [DateTimeOffset]::UtcNow.ToString('o')
            }
            $record | ConvertTo-Json | Set-Content -LiteralPath "$env:USERPROFILE/.psmux/codex-session.json"
        }
        Invoke-PsmuxInitialization @script:Options
        Should -Invoke Invoke-PsmuxCommand -Times $Count -Exactly -ParameterFilter {
            $ArgumentList[0] -eq 'send-keys' -and $ArgumentList[3] -like '*-ResumeCodex*'
        }
    }

    It 'rétablit la capture uniquement sur demande avant la reprise' {
        Mock Invoke-PsmuxCapture {}
        Invoke-PsmuxInitialization @script:Options -EnableCodexCapture $true -LogDirectory $TestDrive
        Should -Invoke Invoke-PsmuxCapture -Times 1 -Exactly
        Should -Invoke Invoke-PsmuxCommand -Times 1 -Exactly -ParameterFilter {
            $ArgumentList[0] -eq 'pipe-pane' -and $ArgumentList[2] -eq 'codex:agent.%7'
        }
        Should -Invoke Invoke-PsmuxCommand -Times 1 -Exactly -ParameterFilter { $ArgumentList[0] -eq 'send-keys' }
    }

    It 'corrige le décalage vertical uniquement à dimensions égales (<Size>, <Height>)' -ForEach @(
        @{ Size = '120x30'; Height = 20; Count = 1 }
        @{ Size = '120x30'; Height = 21; Count = 0 }
        @{ Size = '120x29'; Height = 20; Count = 0 }
    ) {
        $script:Snapshot.sessions[0].windows[0].layout = '81cc,120x30,0,0[120x21,0,0,1,120x8,0,22,2]'
        $script:Snapshot | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $script:Save
        $script:Rows = @("agent|%7|$Size|0|$Height|0|0|1", "agent|%8|$Size|22|8|0|0|1")
        Mock Invoke-PsmuxCommand {
            [pscustomobject]@{ ExitCode = 0; Output = $script:Rows }
        } -ParameterFilter { $ArgumentList[0] -eq 'list-panes' -and $ArgumentList -contains 'codex' }
        Invoke-PsmuxInitialization @script:Options
        Should -Invoke Invoke-PsmuxCommand -Times $Count -Exactly -ParameterFilter {
            ($ArgumentList -join ' ') -eq 'resize-pane -t codex:1.%7 -D 1'
        }
    }

    It 'ne restaure rien si une session existe déjà, même sans main ni codex' {
        $script:Running = @('extra')
        Invoke-PsmuxInitialization @script:Options
        $script:Marker | Should -Not -Exist
        Should -Invoke Invoke-PsmuxCommand -Times 2 -Exactly -ParameterFilter {
            $ArgumentList[0] -eq 'new-session'
        }
    }

    It 'préserve les deux sessions existantes et leur sélection' {
        $script:Running = @('main', 'codex')
        Invoke-PsmuxInitialization @script:Options
        $script:Marker | Should -Not -Exist
        Should -Invoke Invoke-PsmuxCommand -Times 0 -Exactly -ParameterFilter {
            $ArgumentList[0] -notin 'attach', 'list-sessions'
        }
    }

    It 'complète seulement main si la sauvegarde contient uniquement codex' {
        $script:Snapshot.sessions = @($script:Snapshot.sessions[0])
        $script:Snapshot | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $script:Save
        Invoke-PsmuxInitialization @script:Options
        Should -Invoke Invoke-PsmuxCommand -Times 1 -Exactly -ParameterFilter {
            $ArgumentList[0] -eq 'new-session'
        }
        Should -Invoke Invoke-PsmuxCommand -Times 1 -Exactly -ParameterFilter {
            ($ArgumentList -join ' ') -eq 'select-window -t main:git'
        }
    }

    It 'revient à la création normale si <Reason>' -ForEach @(
        @{ Reason = 'le plugin manque'; Fault = 'plugin' }
        @{ Reason = 'la sauvegarde manque'; Fault = 'missing' }
        @{ Reason = 'le JSON est invalide'; Fault = 'json' }
        @{ Reason = 'la structure est incomplète'; Fault = 'empty' }
        @{ Reason = 'un répertoire est indisponible'; Fault = 'directory' }
        @{ Reason = 'last pointe hors du dossier'; Fault = 'outside' }
        @{ Reason = 'une commande contient du code'; Fault = 'command' }
        @{ Reason = 'la restauration est désactivée'; Fault = 'disabled' }
    ) {
        switch ($Fault) {
            'plugin' { Remove-Item -LiteralPath $script:Restore }
            'missing' { Remove-Item -LiteralPath $script:Last }
            'json' { Set-Content -LiteralPath $script:Save -Value '{' }
            'empty' { Set-Content -LiteralPath $script:Save -Value '{"version":2,"sessions":[{"name":"main"}]}' }
            'directory' {
                $script:Snapshot.sessions[0].windows[0].panes[0].directory = Join-Path $TestDrive 'absent'
                $script:Snapshot | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $script:Save
            }
            'outside' {
                $outside = Join-Path $TestDrive (Split-Path -Leaf $script:Save)
                Copy-Item -LiteralPath $script:Save -Destination $outside
                Set-Content -LiteralPath $script:Last -Value $outside
            }
            'command' {
                $script:Snapshot.sessions[0].windows[0].panes[0].command = 'echo unsafe; #/python'
                $script:Snapshot | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $script:Save
            }
            'disabled' { $script:Options.EnableSessionRestore = $false }
        }
        Invoke-PsmuxInitialization @script:Options -WarningAction SilentlyContinue
        $script:Marker | Should -Not -Exist
        Should -Invoke Invoke-PsmuxCommand -Times 2 -Exactly -ParameterFilter {
            $ArgumentList[0] -eq 'new-session'
        }
        Should -Invoke Invoke-PsmuxCommand -Times 1 -Exactly -ParameterFilter {
            $ArgumentList[0] -eq 'send-keys' -and $ArgumentList[3] -eq "& 'C:\resolved\codex.exe'"
        }
    }

    It 'ne saisit rien dans un volet restauré si <Reason>' -ForEach @(
        @{ Reason = 'Codex tourne déjà'; Fault = 'busy' }
        @{ Reason = 'node_repl tourne déjà'; Fault = 'repl' }
        @{ Reason = 'le titre est ambigu'; Fault = 'duplicate' }
        @{ Reason = 'une saisie est en cours'; Fault = 'input' }
        @{ Reason = 'un client est attaché'; Fault = 'attached' }
        @{ Reason = 'le répertoire a changé'; Fault = 'directory' }
        @{ Reason = 'la sauvegarde indique un shell'; Fault = 'shell' }
        @{ Reason = 'le plugin a omis un volet malgré un code 0'; Fault = 'partial' }
        @{ Reason = 'la reprise est désactivée'; Fault = 'disabled' }
        @{ Reason = 'Codex est introuvable'; Fault = 'missing' }
        @{ Reason = 'la restauration a échoué après la création'; Fault = 'failed' }
    ) {
        switch ($Fault) {
            'busy' { $script:Agent = $script:Agent.Replace('|pwsh|', '|codex|') }
            'repl' { $script:Agent = $script:Agent.Replace('|pwsh|', '|node_repl|') }
            'duplicate' { $script:Agent = @($script:Agent, $script:Agent.Replace('%7', '%8')) }
            'input' { $script:Prompt += ' Get-Process' }
            'attached' { $script:Agent = $script:Agent.Replace('|pwsh|0|', '|pwsh|1|') }
            'directory' { $script:Agent = $script:Agent.Replace($TestDrive, 'C:\Other') }
            'shell' {
                $script:Snapshot.sessions[0].windows[0].panes[0].command = 'pwsh'
                $script:Snapshot | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $script:Save
            }
            'partial' {
                Mock Invoke-PsmuxCommand {
                    [pscustomobject]@{ ExitCode = 0; Output = @('agent') }
                } -ParameterFilter { $ArgumentList[0] -eq 'list-panes' -and $ArgumentList -contains 'codex' }
            }
            'disabled' { $script:Options.EnableCodexResume = $false }
            'missing' {
                Mock Get-PsmuxInitApplicationPath { throw 'Absent' } -ParameterFilter { $Name -eq 'codex' }
            }
            'failed' { Add-Content -LiteralPath $script:Restore -Value 'exit 1' }
        }
        Invoke-PsmuxInitialization @script:Options -WarningAction SilentlyContinue
        $script:Marker | Should -Exist
        Should -Invoke Invoke-PsmuxCommand -Times 0 -Exactly -ParameterFilter {
            $ArgumentList[0] -in 'new-session', 'send-keys', 'kill-session'
        }
        Should -Invoke Invoke-PsmuxCommand -Times 1 -Exactly -ParameterFilter { $Interactive }
    }
}

Describe 'Association de la conversation Codex au volet agent' {
    BeforeEach {
        $script:PreviousProfile = $env:USERPROFILE
        $script:PreviousSession = $env:PSMUX_SESSION
        $script:PreviousPane = $env:TMUX_PANE
        $env:USERPROFILE = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $env:PSMUX_SESSION = 'codex'
        $env:TMUX_PANE = '%7'
        $null = New-Item -ItemType Directory -Path "$env:USERPROFILE/.psmux"
        $script:State = Join-Path $env:USERPROFILE '.psmux/codex-session.json'
        $script:SessionId = [guid]::NewGuid().ToString()
        $script:EventData = @{
            hook_event_name = 'SessionStart'
            source = 'startup'
            session_id = $script:SessionId
            cwd = $TestDrive
            transcript_path = 'private'
            model = 'private'
        }
        $script:LiveAgent = "codex|agent|%7|agent: codex|codex|1|0|0|1|$TestDrive|42"
        Mock Get-PsmuxInitApplicationPath { 'C:\resolved\psmux.exe' }
        Mock Invoke-PsmuxCommand {
            [pscustomobject]@{ ExitCode = 0; Output = @($script:LiveAgent) }
        }
    }

    AfterEach {
        $env:USERPROFILE = $script:PreviousProfile
        $env:PSMUX_SESSION = $script:PreviousSession
        $env:TMUX_PANE = $script:PreviousPane
    }

    It 'ignore le hook hors de PSMux, sans sortie ni exécution du profil' {
        $env:PSMUX_SESSION = $null
        $env:TMUX_PANE = $null
        $template = Join-Path (Split-Path -Parent $PSScriptRoot) 'tools/psmux-codex-hooks.json'
        $hook = (Get-Content -LiteralPath $template -Raw | ConvertFrom-Json).hooks.SessionStart[0].hooks[0]
        $hook.type | Should -Be 'command'
        $hook.command | Should -Match 'pwsh.exe -NoLogo -NoProfile -NonInteractive .+ -SaveCodexSession'
        $output = $script:EventData | ConvertTo-Json -Compress |
            & $script:PwshExecutable -NoProfile -NonInteractive -File $script:PsmuxInitPathUnderTest `
                -SaveCodexSession 2>&1
        $LASTEXITCODE | Should -Be 0
        $output | Should -BeNullOrEmpty
        $script:State | Should -Not -Exist
    }

    It 'enregistre seulement les métadonnées et suit le changement de conversation' {
        Save-PsmuxCodexSession -EventData $script:EventData | Should -BeNullOrEmpty
        $record = Get-Content -LiteralPath $script:State -Raw | ConvertFrom-Json
        $record.session_id | Should -Be $script:SessionId
        $record.cwd | Should -Be $TestDrive
        $record.updated_at | Should -Not -BeNullOrEmpty
        @($record.PSObject.Properties.Name) | Should -HaveCount 3
        $script:EventData.session_id = [guid]::NewGuid().ToString()
        $script:EventData.source = 'resume'
        $script:EventData.cwd = "\\?\$TestDrive"
        Save-PsmuxCodexSession -EventData $script:EventData
        (Get-Content -LiteralPath $script:State -Raw | ConvertFrom-Json).session_id |
            Should -Be $script:EventData.session_id
        @(Get-ChildItem -LiteralPath (Split-Path $script:State) -Force) | Should -HaveCount 1
    }

    It 'vérifie la filiation du hook quand PSMux affiche <Command> (<Case>)' -ForEach @(
        @{ Command = 'pwsh'; Case = 'Codex dans le volet'; ParentName = 'codex'; PaneId = 42; Save = $true }
        @{ Command = 'psmux'; Case = 'inventaire du volet'; ParentName = 'codex'; PaneId = 42; Save = $true }
        @{ Command = 'node_repl'; Case = 'Codex dans le volet'; ParentName = 'codex'; PaneId = 42; Save = $true }
        @{ Command = 'node_repl.exe'; Case = 'avec extension'; ParentName = 'codex'; PaneId = 42; Save = $true }
        @{ Command = 'node_repl'; Case = 'sans Codex'; ParentName = 'node_repl'; PaneId = 42; Save = $false }
        @{ Command = 'node_repl'; Case = 'Codex extérieur'; ParentName = 'codex'; PaneId = 43; Save = $false }
        @{ Command = 'node'; Case = 'Node générique'; ParentName = 'codex'; PaneId = 42; Save = $false }
        @{ Command = 'pwsh'; Case = 'shell seul'; ParentName = 'pwsh'; PaneId = 42; Save = $false }
        @{ Command = 'pwsh'; Case = 'Codex extérieur'; ParentName = 'codex'; PaneId = 43; Save = $false }
    ) {
        $script:LiveAgent = "codex|agent|%7|agent: codex|$Command|1|0|0|1|$TestDrive|42"
        $pane = [pscustomobject]@{ Id = $PaneId; ProcessName = 'pwsh'; Parent = $null }
        $caller = [pscustomobject]@{ Id = 51; ProcessName = $ParentName; Parent = $pane }
        $script:HookParent = [pscustomobject]@{ Id = 52; ProcessName = 'cmd'; Parent = $caller }
        Mock Get-Process { [pscustomobject]@{ Parent = $script:HookParent } } -ParameterFilter { $Id -eq $PID }

        Save-PsmuxCodexSession -EventData $script:EventData
        if ($Save) {
            (Get-Content -LiteralPath $script:State -Raw | ConvertFrom-Json).session_id |
                Should -Be $script:SessionId
        }
        else { $script:State | Should -Not -Exist }
    }

    It 'ne remplace pas la conversation pour <Case>' -ForEach @(
        @{ Case = 'Desktop'; Fault = 'outside' }
        @{ Case = 'une autre session'; Fault = 'session' }
        @{ Case = 'le volet shell'; Fault = 'pane' }
        @{ Case = 'un volet ambigu'; Fault = 'duplicate' }
        @{ Case = 'un autre programme'; Fault = 'command' }
        @{ Case = 'un autre dossier'; Fault = 'directory' }
        @{ Case = 'un autre événement'; Fault = 'event' }
        @{ Case = 'un UUID vide'; Fault = 'nil' }
        @{ Case = 'un identifiant forgé'; Fault = 'invalid' }
    ) {
        Set-Content -LiteralPath $script:State -Value 'initial' -NoNewline
        switch ($Fault) {
            'outside' { $env:PSMUX_SESSION = $null; $env:TMUX_PANE = $null }
            'session' { $env:PSMUX_SESSION = 'main' }
            'pane' { $env:TMUX_PANE = '%8' }
            'duplicate' { $script:LiveAgent = @($script:LiveAgent, $script:LiveAgent.Replace('%7', '%8')) }
            'command' { $script:LiveAgent = $script:LiveAgent.Replace('|codex|1|', '|pwsh|1|') }
            'directory' { $script:EventData.cwd = $env:USERPROFILE }
            'event' { $script:EventData.hook_event_name = 'SessionEnd' }
            'nil' { $script:EventData.session_id = [guid]::Empty.ToString() }
            'invalid' { $script:EventData.session_id = "bad'; exit 2" }
        }
        Save-PsmuxCodexSession -EventData $script:EventData
        Get-Content -LiteralPath $script:State -Raw | Should -BeExactly 'initial'
        if ($Fault -in 'outside', 'session') {
            Should -Invoke Invoke-PsmuxCommand -Times 0 -Exactly
        }
    }

    It 'choisit la bonne commande de reprise pour <Case>' -ForEach @(
        @{ Case = 'la conversation liée'; Mode = 'valid' }
        @{ Case = 'aucun fichier'; Mode = 'absent' }
        @{ Case = 'un état illisible'; Mode = 'invalid' }
        @{ Case = 'un état sans horodatage'; Mode = 'incomplete' }
        @{ Case = 'un identifiant non UUID'; Mode = 'name' }
        @{ Case = 'un autre répertoire'; Mode = 'other' }
        @{ Case = 'une conversation disparue'; Mode = 'gone' }
        @{ Case = 'une interruption utilisateur'; Mode = 'cancel' }
    ) {
        $cli = Join-Path $env:USERPROFILE "outil d'équipe.cmd"
        $code = switch ($Mode) { 'gone' { 1 } 'cancel' { 130 } default { 0 } }
        Set-Content -LiteralPath $cli -Encoding ascii -Value @(
            '@echo off'
            'echo CALL %*'
            'if "%2"=="" exit /b 0'
            "exit /b $code"
        )
        if ($Mode -ne 'absent') {
            Save-PsmuxCodexSession -EventData $script:EventData
            if ($Mode -eq 'invalid') { Set-Content -LiteralPath $script:State -Value '{' }
            if ($Mode -in 'name', 'other', 'incomplete') {
                $record = Get-Content -LiteralPath $script:State -Raw | ConvertFrom-Json
                if ($Mode -eq 'name') { $record.session_id = '--last' }
                elseif ($Mode -eq 'incomplete') { $record.updated_at = $null }
                else { $record.cwd = $env:USERPROFILE }
                $record | ConvertTo-Json | Set-Content -LiteralPath $script:State
            }
        }
        Push-Location -LiteralPath $TestDrive
        try {
            $output = & $script:PwshExecutable -NoProfile -NonInteractive -File $script:PsmuxInitPathUnderTest `
                -ResumeCodex $cli 2>&1
        }
        finally { Pop-Location }
        $calls = @($output | Where-Object { $_ -like 'CALL *' })
        if ($Mode -in 'valid', 'gone', 'cancel') {
            $calls[0] | Should -BeExactly "CALL resume $script:SessionId"
            if ($Mode -eq 'gone') {
                $calls | Should -HaveCount 2
                $calls[1] | Should -BeExactly 'CALL resume'
            }
            else { $calls | Should -HaveCount 1 }
        }
        else {
            $calls | Should -HaveCount 1
            $calls[0] | Should -BeExactly 'CALL resume'
        }
    }
}

Describe 'Capture binaire PSMux' {
    BeforeEach {
        $script:captureRoot = (New-Item -Path (Join-Path $TestDrive ([guid]::NewGuid())) -ItemType Directory).FullName
    }

    It 'refuse les chemins ambigus, distants, non fichiers ou absents' {
        foreach ($invalid in @('relative', '\\localhost\share', 'HKCU:\Software', '\\?\C:\Temp',
                'C:\tmp:flux', 'C:\tmp\..\cible', (Join-Path $captureRoot 'absent'))) {
            { Invoke-PsmuxCapture -LogDirectory $invalid } | Should -Throw '*LogDirectory*'
        }
    }

    It 'refuse une jonction dans les ancêtres du répertoire' {
        $target = (New-Item -Path (Join-Path $captureRoot 'cible') -ItemType Directory).FullName
        $link = New-Item -Path (Join-Path $captureRoot 'jonction') -ItemType Junction -Target $target -ErrorAction Stop
        try {
            { Invoke-PsmuxCapture -LogDirectory $link.FullName } | Should -Throw '*jonction*'
            @(Get-ChildItem -LiteralPath $target).Count | Should -Be 0
        }
        finally {
            $link.Delete()
        }
    }

    It 'refuse un répertoire de capture préexistant avec des droits hérités' {
        $directory = New-Item -ItemType Directory -Path (Join-Path $captureRoot 'psmux-codex-capture')
        { Invoke-PsmuxCapture -LogDirectory $captureRoot } | Should -Throw '*DACL*'
        @(Get-ChildItem -LiteralPath $directory.FullName).Count | Should -Be 0
    }

    It 'refuse un lien physique et libère les fichiers après un échec' {
        Invoke-PsmuxCapture -LogDirectory $captureRoot
        $archive = Join-Path $captureRoot 'psmux-codex-capture/codex-capture.previous.log'
        $otherName = Join-Path $captureRoot 'autre.log'
        $null = New-Item -Path $otherName -ItemType HardLink -Target $archive -ErrorAction Stop
        { Invoke-PsmuxCapture -LogDirectory $captureRoot } | Should -Throw '*liens*'
        Remove-Item -LiteralPath $otherName
        Invoke-PsmuxCapture -LogDirectory $captureRoot
    }

    It 'refuse des droits de lecture supplémentaires sur un journal existant' {
        Invoke-PsmuxCapture -LogDirectory $captureRoot
        $file = Get-Item -LiteralPath (Join-Path $captureRoot 'psmux-codex-capture/codex-capture.log')
        $acl = [System.IO.FileSystemAclExtensions]::GetAccessControl($file, 'Access')
        $everyone = [System.Security.Principal.SecurityIdentifier]::new('S-1-1-0')
        $acl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new($everyone, 'Read', 'Allow'))
        [System.IO.FileSystemAclExtensions]::SetAccessControl($file, $acl)
        { Invoke-PsmuxCapture -LogDirectory $captureRoot } | Should -Throw '*autre compte*'
        $file.Length | Should -Be 0
    }

    It 'reprend un fichier plein et effectue la rotation au premier nouvel octet' {
        Invoke-PsmuxCapture -LogDirectory $captureRoot
        $directory = Join-Path $captureRoot 'psmux-codex-capture'
        $current = Join-Path $directory 'codex-capture.log'
        $archive = Join-Path $directory 'codex-capture.previous.log'
        $bytes = [byte[]]::new(5MB)
        $bytes[-1] = 97
        [System.IO.File]::WriteAllBytes($current, $bytes)
        Invoke-PsmuxCapture -LogDirectory $captureRoot -InputStream ([System.IO.Stream]::Null)
        (Get-Item -LiteralPath $archive).Length | Should -Be 0
        $tail = [System.IO.MemoryStream]::new([byte[]] @(98))
        try {
            Invoke-PsmuxCapture -LogDirectory $captureRoot -InputStream $tail
        }
        finally {
            $tail.Dispose()
        }
        [System.Linq.Enumerable]::SequenceEqual([System.IO.File]::ReadAllBytes($archive), $bytes) | Should -BeTrue
        [System.IO.File]::ReadAllBytes($current) | Should -Be 98
    }

    It 'réserve le répertoire et les deux fichiers au compte courant' {
        Invoke-PsmuxCapture -LogDirectory $captureRoot
        $directory = Get-Item -LiteralPath (Join-Path $captureRoot 'psmux-codex-capture')
        $children = @(Get-ChildItem -LiteralPath $directory.FullName)
        $children.Count | Should -Be 2
        $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        try {
            foreach ($item in (@($directory) + $children)) {
                $acl = Get-Acl -LiteralPath $item.FullName
                $acl.AreAccessRulesProtected | Should -BeTrue
                $acl.GetOwner([System.Security.Principal.SecurityIdentifier]) | Should -Be $identity.User
                $rules = $acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])
                $rules.Count | Should -Be 1
                $rules[0].IdentityReference | Should -Be $identity.User
                $rules[0].AccessControlType | Should -Be 'Allow'
            }
        }
        finally {
            $identity.Dispose()
        }
    }

    It 'conserve le suffixe binaire exact après plusieurs rotations depuis le compagnon déployé seul' {
        $directory = Join-Path $captureRoot 'répertoire avec espaces'
        $null = New-Item -ItemType Directory -Path $directory
        $companion = Join-Path $directory 'Initialize-PsmuxWorkspace.ps1'
        Copy-Item -LiteralPath $script:PsmuxInitPathUnderTest -Destination $companion
        $legacy = Join-Path $directory 'codex.log'
        [System.IO.File]::WriteAllText($legacy, 'ancien')
        $pipeCommand = Get-PsmuxCaptureCommand -CompanionPath $companion -LogDirectory $directory
        $pipeCommand | Should -Not -Match ([regex]::Escape($directory))
        $info = [System.Diagnostics.ProcessStartInfo]::new($script:PwshExecutable, $pipeCommand.Substring(5))
        $info.UseShellExecute = $false
        $info.RedirectStandardInput = $true
        $info.RedirectStandardError = $true
        $info.CreateNoWindow = $true
        $bytes = [byte[]]::new(15MB + 731)
        [Random]::new(65537).NextBytes($bytes)
        $process = [System.Diagnostics.Process]::Start($info)
        try {
            $process.StandardInput.BaseStream.Write($bytes)
            $process.StandardInput.Close()
            $process.WaitForExit(30000) | Should -BeTrue
            $process.ExitCode | Should -Be 0 -Because $process.StandardError.ReadToEnd()
        }
        finally {
            if (-not $process.HasExited) { $process.Kill() }
            $process.Dispose()
        }
        $captured = Join-Path $directory 'psmux-codex-capture'
        $archive = [System.IO.File]::ReadAllBytes((Join-Path $captured 'codex-capture.previous.log'))
        $current = [System.IO.File]::ReadAllBytes((Join-Path $captured 'codex-capture.log'))
        $archive.Length | Should -Be 5MB
        $current.Length | Should -Be 731
        [System.Linq.Enumerable]::SequenceEqual($archive, [System.Linq.Enumerable]::Take(
            [System.Linq.Enumerable]::Skip($bytes, 10MB), 5MB)) | Should -BeTrue
        [System.Linq.Enumerable]::SequenceEqual($current, [System.Linq.Enumerable]::Skip($bytes, 15MB)) | Should -BeTrue
        [System.IO.File]::ReadAllText($legacy) | Should -BeExactly 'ancien'
    }
}
