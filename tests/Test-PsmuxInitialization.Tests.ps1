param(
    [string] $PsmuxInitPath = (Join-Path (Split-Path $PSScriptRoot -Parent) 'tools/Initialize-PsmuxWorkspace.ps1')
)

BeforeAll {
    $script:PsmuxInitPathUnderTest = (Resolve-Path -LiteralPath $PsmuxInitPath).ProviderPath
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
        . ([scriptblock]::Create($definition.Extent.Text))
    }

    $script:PwshExecutable = (Get-Process -Id $PID).Path
}

Describe 'Garde non interactif psmux-init' {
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

Describe 'Détection des sessions psmux' {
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

Describe 'Validation des prérequis avant mutation' {
    BeforeEach {
        Mock Get-PsmuxInitApplicationPath {
            param($Name, $MissingMessage)
            if ($Name -eq 'psmux') { return 'C:\resolved\psmux.exe' }
            if ($Name -eq 'codex') { return 'C:\resolved\codex.exe' }
            throw "Application inattendue : $Name"
        }
        Mock Test-PsmuxSession { $false }
        Mock Invoke-PsmuxCommand { throw 'Aucune mutation psmux attendue' }
    }

    It 'refuse un répertoire obligatoire absent avant toute mutation psmux' {
        Mock Test-Path {
            param($LiteralPath, $PathType)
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
}

Describe 'Orchestration psmux robuste' {
    BeforeEach {
        $script:Prerequisites = [pscustomobject]@{
            PsmuxExecutablePath = 'C:\resolved\psmux.exe'
            MainToolsPath = 'C:\Example\Tools'
            CodexWorkspacePath = 'C:\Example\Workspace'
            GDrivePath = 'D:\Example'
            LogPath = Join-Path $TestDrive 'codex.log'
        }
        $workspacePaths = @{
            MainToolsPath = $script:Prerequisites.MainToolsPath
            CodexWorkspacePath = $script:Prerequisites.CodexWorkspacePath
            GDrivePath = $script:Prerequisites.GDrivePath
        }
        Mock Get-PsmuxInitApplicationPath { $script:Prerequisites.PsmuxExecutablePath }
        Mock Get-PsmuxInitContext { $script:Prerequisites }
    }

    It 'utilise exclusivement le chemin psmux résolu lorsque les sessions existent déjà' {
        Mock Test-PsmuxSession { $true }
        Mock Get-PsmuxInitContext { throw 'Les répertoires de création sont indisponibles' }
        Mock Invoke-PsmuxCommand {
            [pscustomobject]@{ ExitCode = 0; Output = @() }
        }

        Invoke-PsmuxInitialization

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

        { Invoke-PsmuxInitialization @workspacePaths } | Should -Throw '*split simulé*'

        Should -Invoke Invoke-PsmuxCommand -Times 1 -Exactly -ParameterFilter {
            $ArgumentList[0] -eq 'kill-session' -and $ArgumentList -contains 'main'
        }
        Should -Invoke Invoke-PsmuxCommand -Times 0 -Exactly -ParameterFilter {
            $ArgumentList[0] -eq 'kill-session' -and $ArgumentList -contains 'codex'
        }
    }

    It 'valide le pane ID et nettoie codex si la création retourne un identifiant invalide' {
        Set-Content -LiteralPath $script:Prerequisites.LogPath -Value 'journal déjà présent'
        Mock Test-PsmuxSession {
            param($ExecutablePath, $Name)
            return $Name -eq 'main'
        }
        Mock Invoke-PsmuxCommand {
            if ($ArgumentList[0] -eq 'new-session' -and $ArgumentList -contains 'codex') {
                return [pscustomobject]@{ ExitCode = 0; Output = @('identifiant-invalide') }
            }
            return [pscustomobject]@{ ExitCode = 0; Output = @() }
        }

        { Invoke-PsmuxInitialization @workspacePaths } | Should -Throw '*Identifiant de pane*'

        Should -Invoke Invoke-PsmuxCommand -Times 1 -Exactly -ParameterFilter {
            $ArgumentList[0] -eq 'kill-session' -and $ArgumentList -contains 'codex'
        }
        Get-Content -LiteralPath $script:Prerequisites.LogPath | Should -Be 'journal déjà présent'
    }

    It 'protège le chemin du journal passé à pipe-pane' {
        $logDirectory = Join-Path $TestDrive 'répertoire avec espaces'
        $null = New-Item -ItemType Directory -Path $logDirectory
        $script:Prerequisites.LogPath = Join-Path $logDirectory 'codex.log'
        $script:ExpectedPipeCommand = 'cat >> "{0}"' -f $script:Prerequisites.LogPath

        Mock Test-PsmuxSession {
            param($ExecutablePath, $Name)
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

        Invoke-PsmuxInitialization @workspacePaths

        Should -Invoke Invoke-PsmuxCommand -Times 1 -Exactly -ParameterFilter {
            $ArgumentList[0] -eq 'pipe-pane' -and
            $ArgumentList[-1] -eq $script:ExpectedPipeCommand
        }
    }
}
