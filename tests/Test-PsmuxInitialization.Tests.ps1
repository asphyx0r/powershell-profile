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
