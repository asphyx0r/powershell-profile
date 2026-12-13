param(
    [string] $ProfilePath = (Join-Path (Split-Path $PSScriptRoot -Parent) 'Microsoft.PowerShell_profile.ps1')
)

BeforeAll {
    $script:ProfilePathUnderTest = (Resolve-Path -LiteralPath $ProfilePath).ProviderPath
    $script:ProfileSource = Get-Content -LiteralPath $script:ProfilePathUnderTest -Raw
    $tokens = $null
    $parseErrors = $null
    $script:ProfileAst = [System.Management.Automation.Language.Parser]::ParseFile(
        $script:ProfilePathUnderTest, [ref] $tokens, [ref] $parseErrors
    )
    if ($parseErrors.Count -gt 0) { throw "Le profil contient $($parseErrors.Count) erreur(s) de syntaxe." }

    # Charger uniquement les définitions : ni initialisation interactive, ni fichier local.
    $definitions = $script:ProfileAst.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst]
    }, $false)
    foreach ($definition in $definitions) {
        . ([scriptblock]::Create($definition.Extent.Text))
    }
}

Describe 'Rechargement dans la portée appelante' {
    BeforeEach {
        $caseDirectory = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $caseDirectory
        $caseProfile = Join-Path $caseDirectory 'Microsoft.PowerShell_profile.ps1'
        Set-Content -LiteralPath $caseProfile -Value "function Get-ReloadProbe { 'nouveau' }" -Encoding utf8
    }

    It 'refuse un appel ordinaire qui ne pourrait pas persister les définitions' {
        { Import-PowerShellProfile -Path $caseProfile } | Should -Throw '*dot-sourcing*'
    }

    It 'remplace effectivement une fonction avec . Import-PowerShellProfile' {
        function Get-ReloadProbe { 'ancien' }
        . Import-PowerShellProfile -Path $caseProfile
        Get-ReloadProbe | Should -Be 'nouveau'
    }

    It 'conserve également les définitions du fichier local dans la portée appelante' {
        Set-Content -LiteralPath (Join-Path $caseDirectory 'Microsoft.PowerShell_profile.local.ps1') `
            -Value "function Get-LocalReloadProbe { 'local' }" -Encoding utf8
        # Le profil de production charge lui-même le local. La fixture reproduit ce contrat.
        Add-Content -LiteralPath $caseProfile -Value '. (Join-Path $PSScriptRoot ''Microsoft.PowerShell_profile.local.ps1'')'
        . Import-PowerShellProfile -Path $caseProfile
        Get-LocalReloadProbe | Should -Be 'local'
    }

    It 'refuse un fichier absent' {
        { . Import-PowerShellProfile -Path (Join-Path $caseDirectory 'absent.ps1') } | Should -Throw '*existe pas*'
    }

    It 'valide le fichier local avant toute exécution du principal' {
        $reloadMarker = 'intact'
        Set-Content -LiteralPath $caseProfile -Value '$reloadMarker = ''modifié'''
        Set-Content -LiteralPath (Join-Path $caseDirectory 'Microsoft.PowerShell_profile.local.ps1') -Value 'function Broken {'
        { . Import-PowerShellProfile -Path $caseProfile } | Should -Throw
        $reloadMarker | Should -Be 'intact'
    }

    It 'reste idempotent pour les définitions répétées' {
        . Import-PowerShellProfile -Path $caseProfile
        . Import-PowerShellProfile -Path $caseProfile
        Get-ReloadProbe | Should -Be 'nouveau'
    }
}

Describe 'Contrôle syntaxique sans exécution' {
    BeforeEach {
        $caseDirectory = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $caseDirectory
        $caseProfile = Join-Path $caseDirectory 'Microsoft.PowerShell_profile.ps1'
    }

    It 'accepte un fichier valide sans exécuter son contenu' {
        Set-Content -LiteralPath $caseProfile -Value 'throw ''NE DOIT PAS ETRE EXECUTE'''
        Test-PowerShellProfile -Path $caseProfile | Should -BeTrue
    }

    It 'retourne false pour une syntaxe invalide' {
        Set-Content -LiteralPath $caseProfile -Value 'function Broken {'
        Test-PowerShellProfile -Path $caseProfile -ErrorAction SilentlyContinue | Should -BeFalse
    }

    It 'inclut le local uniquement sur demande explicite' {
        Set-Content -LiteralPath $caseProfile -Value '$x = 1'
        Set-Content -LiteralPath (Join-Path $caseDirectory 'Microsoft.PowerShell_profile.local.ps1') -Value 'function Broken {'
        Test-PowerShellProfile -Path $caseProfile | Should -BeTrue
        Test-PowerShellProfile -Path $caseProfile -IncludeLocal -ErrorAction SilentlyContinue | Should -BeFalse
    }

    It 'accepte un fichier local absent' {
        Set-Content -LiteralPath $caseProfile -Value '$x = 1'
        Test-PowerShellProfile -Path $caseProfile -IncludeLocal | Should -BeTrue
    }
}

Describe 'Sélection des processus psmux' {
    BeforeEach {
        $script:PackageRoot = Join-Path $TestDrive 'marlocarlo.psmux_test'
        Mock Get-ProfilePsmuxPackageDirectory { [pscustomobject]@{ FullName = $script:PackageRoot } }
    }

    It 'retient uniquement les exécutables appartenant au package ciblé' {
        Mock Get-Process {
            [pscustomobject]@{ Id = 101; ProcessName = 'psmux'; Path = (Join-Path $script:PackageRoot 'psmux.exe') }
            [pscustomobject]@{ Id = 102; ProcessName = 'psmux'; Path = (Join-Path $TestDrive 'autre/psmux.exe') }
            [pscustomobject]@{ Id = 103; ProcessName = 'tmux'; Path = (Join-Path $script:PackageRoot 'tmux.exe') }
        }
        $found = @(Get-ProfilePsmuxProcess)
        $found.Id | Should -Be @(101, 103)
    }

    It 'ne confond pas un répertoire avec un autre dont le nom partage le préfixe' {
        Mock Get-Process {
            [pscustomobject]@{ Id = 104; ProcessName = 'pmux'; Path = (Join-Path ($script:PackageRoot + '-autre') 'pmux.exe') }
        }
        @(Get-ProfilePsmuxProcess).Count | Should -Be 0
    }

    It 'refuse un arrêt aveugle lorsque le chemin est inaccessible' {
        Mock Get-Process { [pscustomobject]@{ Id = 105; ProcessName = 'psmux'; Path = $null } }
        { Get-ProfilePsmuxProcess } | Should -Throw '*chemin*'
    }

    It 'ne recherche aucun processus lorsqu''aucun package cible n''existe' {
        Mock Get-ProfilePsmuxPackageDirectory { }
        Mock Get-Process { throw 'Recherche non attendue' }
        @(Get-ProfilePsmuxProcess).Count | Should -Be 0
        Should -Invoke Get-Process -Times 0 -Exactly
    }
}

Describe 'Arrêt psmux protégé' {
    BeforeAll { $script:CurrentTestProcess = Get-Process -Id $PID }
    BeforeEach {
        $script:StoppedForTest = $false
        Mock Test-ProfileInsidePsmux { $false }
        Mock Get-ProfilePsmuxProcess {
            if (-not $script:StoppedForTest) { $script:CurrentTestProcess }
        }
        # Aucun véritable arrêt n’est autorisé dans cette suite.
        Mock Stop-Process { $script:StoppedForTest = $true }
        Mock Wait-Process { }
        Mock Start-Sleep { }
    }

    It 'ne tue aucun processus avec -WhatIf, même accompagné de -Force' {
        Stop-ProfilePsmuxProcess -WhatIf -Force | Should -BeFalse
        Should -Invoke Stop-Process -Times 0 -Exactly
        Should -Invoke Wait-Process -Times 0 -Exactly
        Should -Invoke Start-Sleep -Times 0 -Exactly
    }

    It 'refuse l''arrêt depuis une session psmux même avec -Force' {
        Mock Test-ProfileInsidePsmux { $true }
        { Stop-ProfilePsmuxProcess -Force -Confirm:$false } | Should -Throw '*session*psmux*'
        Should -Invoke Stop-Process -Times 0 -Exactly
    }

    It 'arrête uniquement les objets préalablement sélectionnés et confirmés' {
        Stop-ProfilePsmuxProcess -Confirm:$false | Should -BeTrue
        Should -Invoke Stop-Process -Times 1 -Exactly -ParameterFilter {
            $InputObject.Id -eq $script:CurrentTestProcess.Id -and $Force
        }
    }

    It 'échoue si de nouvelles sessions verrouillent encore le package' {
        Mock Get-ProfilePsmuxProcess { $script:CurrentTestProcess }
        { Stop-ProfilePsmuxProcess -Confirm:$false } | Should -Throw '*processus*'
        Should -Invoke Stop-Process -Times 1 -Exactly
    }

    It 'ne continue pas la préparation après un refus d''arrêt' {
        Mock Stop-ProfilePsmuxProcess { $false }
        Assert-ProfilePsmuxUpdateReady -Confirm:$false | Should -BeFalse
    }
}

Describe 'Décisions de maintenance psmux' {
    BeforeEach {
        $script:ActualVersion = '1.2.2'
        $script:TargetVersion = '1.2.3'
        $script:InstalledPackage = [pscustomobject]@{ InstalledVersion = '1.2.2'; IsUpdateAvailable = $true }
        Mock Test-ProfileInsidePsmux { $false }
        Mock Get-ProfileWinGetAvailableVersion { $script:TargetVersion }
        Mock Get-ProfileWinGetInstalledPackage { $script:InstalledPackage }
        Mock Get-ProfilePsmuxInstalledVersion { $script:ActualVersion }
        Mock Assert-ProfilePsmuxUpdateReady { $true }
        Mock Invoke-ProfileWinGetCommand { $script:ActualVersion = $script:TargetVersion; 0 }
    }

    It 'ne consulte ni réseau ni dépendances en simulation' {
        Invoke-ProfilePsmuxPackageMaintenance -WhatIf -Force -Repair
        Should -Invoke Get-ProfileWinGetAvailableVersion -Times 0 -Exactly
        Should -Invoke Assert-ProfilePsmuxUpdateReady -Times 0 -Exactly
        Should -Invoke Invoke-ProfileWinGetCommand -Times 0 -Exactly
    }

    It 'ne réinstalle pas une version déjà à jour' {
        $script:ActualVersion = '1.2.3'
        Invoke-ProfilePsmuxPackageMaintenance -Confirm:$false
        Should -Invoke Invoke-ProfileWinGetCommand -Times 0 -Exactly
    }

    It 'ne rétrograde jamais une version plus récente, y compris avec -Repair' {
        $script:ActualVersion = '1.3.0'
        { Invoke-ProfilePsmuxPackageMaintenance -Repair -Confirm:$false } | Should -Throw '*rétrograd*'
        Should -Invoke Invoke-ProfileWinGetCommand -Times 0 -Exactly
    }

    It 'compare numériquement les versions, et non lexicalement' {
        $script:ActualVersion = '1.2.9'
        $script:TargetVersion = '1.2.10'
        Invoke-ProfilePsmuxPackageMaintenance -Confirm:$false
        Should -Invoke Invoke-ProfileWinGetCommand -Times 1 -Exactly -ParameterFilter {
            $ArgumentList[0] -eq 'upgrade' -and $ArgumentList -contains '1.2.10'
        }
    }

    It 'utilise upgrade sans --force pour une mise à jour normale' {
        Invoke-ProfilePsmuxPackageMaintenance -Confirm:$false
        Should -Invoke Invoke-ProfileWinGetCommand -Times 1 -Exactly -ParameterFilter {
            $ArgumentList[0] -eq 'upgrade' -and $ArgumentList -notcontains '--force' -and
            $ArgumentList -contains '--version' -and $ArgumentList -contains '1.2.3'
        }
    }

    It 'utilise install sans --force pour un package absent' {
        $script:ActualVersion = $null
        $script:InstalledPackage = $null
        Invoke-ProfilePsmuxPackageMaintenance -Confirm:$false
        Should -Invoke Invoke-ProfileWinGetCommand -Times 1 -Exactly -ParameterFilter {
            $ArgumentList[0] -eq 'install' -and $ArgumentList -notcontains '--force'
        }
    }

    It 'exige -Repair quand WinGet se déclare à jour mais que le binaire est ancien' {
        $script:InstalledPackage = [pscustomobject]@{ InstalledVersion = '1.2.3'; IsUpdateAvailable = $false }
        { Invoke-ProfilePsmuxPackageMaintenance -Confirm:$false } | Should -Throw '*-Repair*'
        Should -Invoke Invoke-ProfileWinGetCommand -Times 0 -Exactly
    }

    It 'répare explicitement une incohérence sans supprimer le contrôle du binaire' {
        $script:InstalledPackage = [pscustomobject]@{ InstalledVersion = '1.2.3'; IsUpdateAvailable = $false }
        Invoke-ProfilePsmuxPackageMaintenance -Repair -Confirm:$false
        Should -Invoke Invoke-ProfileWinGetCommand -Times 1 -Exactly -ParameterFilter {
            $ArgumentList[0] -eq 'install' -and $ArgumentList -contains '--force'
        }
        Should -Invoke Get-ProfilePsmuxInstalledVersion -Times 2 -Exactly
    }

    It 'exige une réparation explicite pour un package installé sans binaire lisible' {
        $script:ActualVersion = $null
        { Invoke-ProfilePsmuxPackageMaintenance -Confirm:$false } | Should -Throw '*-Repair*'
        Should -Invoke Invoke-ProfileWinGetCommand -Times 0 -Exactly
    }

    It 'refuse une version réelle non interprétable' {
        $script:ActualVersion = 'version-inconnue'
        { Invoke-ProfilePsmuxPackageMaintenance -Confirm:$false } | Should -Throw '*version*'
        Should -Invoke Invoke-ProfileWinGetCommand -Times 0 -Exactly
    }

    It 'ne lance pas WinGet après une annulation de l''arrêt' {
        Mock Assert-ProfilePsmuxUpdateReady { $false }
        { Invoke-ProfilePsmuxPackageMaintenance -Confirm:$false } | Should -Throw '*annul*'
        Should -Invoke Invoke-ProfileWinGetCommand -Times 0 -Exactly
    }

    It 'détecte un succès WinGet qui n''a pas mis à jour le binaire' {
        Mock Invoke-ProfileWinGetCommand { 0 }
        { Invoke-ProfilePsmuxPackageMaintenance -Confirm:$false } | Should -Throw '*version attendue*'
    }

    It 'accepte une version cible effectivement obtenue malgré un code WinGet non nul' {
        Mock Invoke-ProfileWinGetCommand { $script:ActualVersion = $script:TargetVersion; 1 }
        { Invoke-ProfilePsmuxPackageMaintenance -Confirm:$false -WarningAction SilentlyContinue } | Should -Not -Throw
    }
}

Describe 'Points d''entrée de maintenance' {
    BeforeEach {
        Mock Test-ProfileInsidePsmux { $false }
        Mock Invoke-ProfileWinGetCommand { throw 'Aucune exécution native attendue' }
        Mock Get-ProfileWinGetInstalledPackage { throw 'Aucune consultation attendue' }
        Mock Get-ProfileWinGetAvailableVersion { throw 'Aucune consultation attendue' }
    }

    It 'protège chaque point d''entrée avec -WhatIf' {
        Update-WinGetPrerequisite -WhatIf
        Update-PowerShellPrerequisite -WhatIf
        Update-FastfetchPrerequisite -WhatIf
        Update-PsmuxPrerequisite -WhatIf -Force -Repair
        Update-PowerShellPrerequisites -WhatIf -Force -Repair
        Invoke-ProfileWinGetPackageMaintenance -Name PowerShell -WhatIf
        Invoke-ProfileWinGetPackageMaintenance -Name Psmux -WhatIf -Force -Repair
        Should -Invoke Invoke-ProfileWinGetCommand -Times 0 -Exactly
        Should -Invoke Get-ProfileWinGetInstalledPackage -Times 0 -Exactly
        Should -Invoke Get-ProfileWinGetAvailableVersion -Times 0 -Exactly
    }

    It 'ne commence pas la maintenance globale depuis psmux' {
        Mock Test-ProfileInsidePsmux { $true }
        Mock Update-WinGetPrerequisite { throw 'Ne doit pas être appelé' }
        { Update-PowerShellPrerequisites -Force -Confirm:$false } | Should -Throw '*session*psmux*'
        Should -Invoke Update-WinGetPrerequisite -Times 0 -Exactly
    }

    It 'transmet -Repair uniquement à la maintenance psmux' {
        Mock Update-WinGetPrerequisite { }
        Mock Invoke-ProfilePsmuxPackageMaintenance { }
        Update-PsmuxPrerequisite -Repair -Force -Confirm:$false
        Should -Invoke Invoke-ProfilePsmuxPackageMaintenance -Times 1 -Exactly -ParameterFilter { $Repair -and $Force }
    }
}

Describe 'Frontières des arguments natifs' {
    BeforeEach {
        $script:PwshExecutable = (Get-Process -Id $PID).Path
        Mock Get-ProfileWinGetPath { $script:PwshExecutable }
        # TestDrive est partagé par le bloc : chaque cas possède ses propres fichiers.
        # Ne pas réécrire une sonde utilisée par un cas précédent.
        $nativeCaseDirectory = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $nativeCaseDirectory -ErrorAction Stop
        $nativeProbe = Join-Path $nativeCaseDirectory 'native probe.ps1'
        $nativeOutput = Join-Path $nativeCaseDirectory 'arguments.json'
        @'
param([string] $OutputFile)
[System.IO.File]::WriteAllText($OutputFile, (ConvertTo-Json -InputObject @($args) -Compress))
exit 23
'@ | Set-Content -LiteralPath $nativeProbe -Encoding utf8 -ErrorAction Stop
    }

    It 'ne démarre même pas un exécutable en simulation' {
        Invoke-ProfileWinGetCommand -ArgumentList @('install', '--id', 'fictif') -WhatIf | Should -BeNullOrEmpty
        Should -Invoke Get-ProfileWinGetPath -Times 0 -Exactly
    }

    It 'préserve espaces, guillemets, accents, chaîne vide et antislash final en mode silencieux' {
        $expected = @('avec espaces', 'dit "bonjour"', 'été', '', 'C:\avec espace\')
        $exitCode = Invoke-ProfileWinGetCommand -Quiet -Confirm:$false -ArgumentList (
            @('-NoProfile', '-NonInteractive', '-File', $nativeProbe, $nativeOutput) + $expected
        )
        $exitCode | Should -Be 23
        @(Get-Content -LiteralPath $nativeOutput -Raw | ConvertFrom-Json) | Should -Be $expected
    }

    It 'conserve les mêmes frontières d''arguments en mode visible' {
        $expected = @('avec espaces', 'dit "bonjour"', 'été', '', 'C:\avec espace\')
        $exitCode = Invoke-ProfileWinGetCommand -Confirm:$false -ArgumentList (
            @('-NoProfile', '-NonInteractive', '-File', $nativeProbe, $nativeOutput) + $expected
        )
        $exitCode | Should -Be 23
        @(Get-Content -LiteralPath $nativeOutput -Raw | ConvertFrom-Json) | Should -Be $expected
    }

    It 'refuse une liste nulle avant toute recherche ou exécution native' {
        { Invoke-ProfileWinGetCommand -ArgumentList $null -Confirm:$false } | Should -Throw
        Should -Invoke Get-ProfileWinGetPath -Times 0 -Exactly
    }

    It 'refuse une collection sans argument avant toute recherche ou exécution native' {
        { Invoke-ProfileWinGetCommand -ArgumentList @() -Confirm:$false } | Should -Throw
        Should -Invoke Get-ProfileWinGetPath -Times 0 -Exactly
    }

    It 'préserve des arguments vides consécutifs en début et fin de liste' {
        $expected = @('', '', 'milieu', '', '')
        $exitCode = Invoke-ProfileWinGetCommand -Quiet -Confirm:$false -ArgumentList (
            @('-NoProfile', '-NonInteractive', '-File', $nativeProbe, $nativeOutput) + $expected
        )
        $exitCode | Should -Be 23
        @(Get-Content -LiteralPath $nativeOutput -Raw | ConvertFrom-Json) | Should -Be $expected
    }

    It 'draine simultanément stdout et stderr volumineux sans bloquer' {
        # Une seconde sonde distincte évite aussi toute réécriture dans ce cas.
        $streamProbe = Join-Path $nativeCaseDirectory 'stream probe.ps1'
        @'
[Console]::Out.Write(('x' * 200000))
[Console]::Error.Write(('y' * 200000))
exit 0
'@ | Set-Content -LiteralPath $streamProbe -Encoding utf8 -ErrorAction Stop
        Invoke-ProfileWinGetCommand -Quiet -Confirm:$false -ArgumentList @(
            '-NoProfile', '-NonInteractive', '-File', $streamProbe
        ) | Should -Be 0
    }
}

Describe 'Chargement isolé et non-régression' {
    It 'quitte immédiatement sans effet de bord lorsque le profil interactif est désactivé (<LoadCount> chargement(s))' -ForEach @(
        @{ LoadCount = 1 }
        @{ LoadCount = 2 }
    ) {
        $isolatedDirectory = Join-Path $TestDrive ('isolated-' + $LoadCount)
        $null = New-Item -ItemType Directory -Path $isolatedDirectory
        $isolatedProfile = Join-Path $isolatedDirectory 'Microsoft.PowerShell_profile.ps1'
        Copy-Item -LiteralPath $script:ProfilePathUnderTest -Destination $isolatedProfile
        $shell = [powershell]::Create()
        try {
            $null = $shell.AddScript({
                param($path, $loadCount)
                $previousEditor = $env:EDITOR
                $previousVisual = $env:VISUAL
                $previousSkip = $env:POWERSHELL_PROFILE_SKIP_INTERACTIVE
                try {
                    $env:EDITOR = 'éditeur préexistant'
                    $env:VISUAL = 'éditeur visuel préexistant'
                    $env:POWERSHELL_PROFILE_SKIP_INTERACTIVE = '1'
                    $beforeErrorPreference = $ErrorActionPreference
                    for ($loadIndex = 0; $loadIndex -lt $loadCount; $loadIndex++) {
                        . $path
                    }
                    # Conserver aussi les erreurs silencieuses, absentes du flux visible.
                    $profileErrorDetails = @($Error | ForEach-Object {
                        '{0}: {1}{2}{3}' -f $_.FullyQualifiedErrorId, $_.Exception.Message,
                            [Environment]::NewLine, $_.InvocationInfo.PositionMessage
                    })
                    [pscustomobject]@{
                        Editor = $env:EDITOR
                        Visual = $env:VISUAL
                        ErrorPreferenceUnchanged = ($ErrorActionPreference -eq $beforeErrorPreference)
                        ToolsLoaded = @(Get-Module Pester, PSScriptAnalyzer, 'posh-git', PSReadLine).Count
                        CodexCommandPresent = (Test-Path -LiteralPath Function:\psmux-codex)
                        ProfileVersionPresent = ($null -ne $ExecutionContext.SessionState.PSVariable.Get('PowerShellProfileVersion'))
                        GuardFunctionPresent = (Test-Path -LiteralPath Function:\Test-ProfileInteractiveSession)
                        ShellAdminCommandPresent = (Test-Path -LiteralPath Function:\Get-ShellAdminStatus)
                        TimerRemoved = ($null -eq $ExecutionContext.SessionState.PSVariable.Get('__profileLoadTimer'))
                        ProfileErrorDetails = $profileErrorDetails
                    }
                }
                finally {
                    $env:EDITOR = $previousEditor
                    $env:VISUAL = $previousVisual
                    $env:POWERSHELL_PROFILE_SKIP_INTERACTIVE = $previousSkip
                }
            }).AddArgument($isolatedProfile).AddArgument($LoadCount)
            $result = @($shell.Invoke())
            $details = @($shell.Streams.Error | ForEach-Object { $_.ToString() }) + @(
                $result | ForEach-Object { $_.ProfileErrorDetails }
            )
            $reason = if ($details.Count -gt 0) {
                "le chargement ne doit produire aucune erreur ; détails :`n" + ($details -join "`n")
            }
            else { 'le chargement et ses vérifications ne doivent produire aucune erreur' }
            $shell.HadErrors | Should -BeFalse -Because $reason
            $result.Count | Should -Be 1
            @($result[0].ProfileErrorDetails).Count | Should -Be 0 -Because $reason
            $shell.Streams.Information.Count | Should -Be 0
            $result[0].Editor | Should -Be 'éditeur préexistant'
            $result[0].Visual | Should -Be 'éditeur visuel préexistant'
            $result[0].ToolsLoaded | Should -Be 0
            $result[0].ErrorPreferenceUnchanged | Should -BeTrue
            $result[0].CodexCommandPresent | Should -BeFalse
            $result[0].ProfileVersionPresent | Should -BeFalse
            $result[0].GuardFunctionPresent | Should -BeFalse
            $result[0].ShellAdminCommandPresent | Should -BeFalse
            $result[0].TimerRemoved | Should -BeTrue
        }
        finally { $shell.Dispose() }
    }

    It 'ne lance aucune maintenance dans les instructions de premier niveau' {
        $rootCommands = $script:ProfileAst.FindAll({
            param($node)
            if ($node -isnot [System.Management.Automation.Language.CommandAst]) { return $false }
            $parent = $node.Parent
            while ($null -ne $parent) {
                if ($parent -is [System.Management.Automation.Language.FunctionDefinitionAst]) { return $false }
                $parent = $parent.Parent
            }
            return $node.GetCommandName() -match '^(Install-|Update-|Repair-|Stop-Process$|Invoke-Profile.*Maintenance$)'
        }, $true)
        @($rootCommands).Count | Should -Be 0
    }

    It 'conserve posh-git actif et ZLocation/Terminal-Icons facultatifs' {
        $script:ProfileSource | Should -Match "(?m)^\s*'posh-git'\s*$"
        $script:ProfileSource | Should -Match "(?m)^\s*#\s*'ZLocation'"
        $script:ProfileSource | Should -Match "(?m)^\s*#\s*'Terminal-Icons'"
    }
}

Describe 'Démarrage automatique de psmux' {
    BeforeEach {
        $profileSection = $script:ProfileSource.IndexOf('# 8. Sessions psmux')
        $startup = Join-Path $TestDrive 'profile-startup.ps1'
        Set-Content -LiteralPath $startup -Value (
            '$__profileInteractive = $true' + [Environment]::NewLine +
            '$__profileLoadTimer = [System.Diagnostics.Stopwatch]::StartNew()' + [Environment]::NewLine +
            $script:ProfileSource.Substring($profileSection)
        )
        $companion = Join-Path $TestDrive 'Psmux-Init.ps1'
        $localProfile = Join-Path $TestDrive 'Microsoft.PowerShell_profile.local.ps1'
        $savedTmux = $env:TMUX
        $env:TMUX = $null
        Mock Get-Command { [pscustomobject]@{ Name = 'psmux' } } -ParameterFilter { $Name -eq 'psmux' }
        Mock Test-ProfileInsidePsmux { $false }
    }

    AfterEach {
        $env:TMUX = $savedTmux
        Remove-Item -LiteralPath $localProfile -ErrorAction SilentlyContinue
    }

    It 'transmet les chemins du profil local au script compagnon' {
        Set-Content -LiteralPath $localProfile -Value @'
$PsmuxWorkspace = @{ MainToolsPath = 'C:\Example\Tools'; CodexWorkspacePath = 'C:\Example\Workspace'; GDrivePath = 'D:\Example' }
'@
        Set-Content -LiteralPath $companion -Value 'param([hashtable] $Workspace) $Workspace.MainToolsPath'

        & $startup | Should -Be 'C:\Example\Tools'
    }

    It 'laisse la console disponible lorsque le rattachement échoue' {
        Set-Content -LiteralPath $localProfile -Value '$PsmuxWorkspace = @{ MainToolsPath = ''C:\Example\Tools'' }'
        Set-Content -LiteralPath $companion -Value 'throw ''rattachement impossible'''

        $output = @(& $startup 3>&1)
        $output.Count | Should -Be 1
        $output[0] | Should -BeOfType ([System.Management.Automation.WarningRecord])
        $output[0].Message | Should -Match 'rattachement impossible'
    }

    It 'ignore le démarrage sans profil local' {
        Set-Content -LiteralPath $companion -Value 'throw ''démarrage inattendu'''

        $output = @(& $startup 3>&1)
        $output.Count | Should -Be 0
    }
}

Describe 'Modules facultatifs absents ou déjà chargés' {
    BeforeAll {
        $moduleStart = $script:ProfileSource.IndexOf('$profileModules = @(')
        $moduleEnd = $script:ProfileSource.IndexOf('# 8. Sessions psmux', $moduleStart)
        if ($moduleStart -lt 0 -or $moduleEnd -le $moduleStart) {
            throw 'Bornes introuvables pour le bloc des modules facultatifs.'
        }
        $script:OptionalModuleBlock = [scriptblock]::Create(
            $script:ProfileSource.Substring($moduleStart, $moduleEnd - $moduleStart)
        )
        $readLineStart = $script:ProfileSource.IndexOf('# 5. PSReadLine')
        $readLineEnd = $script:ProfileSource.IndexOf('# 6. Fonctions utilitaires', $readLineStart)
        if ($readLineStart -lt 0 -or $readLineEnd -le $readLineStart) {
            throw 'Bornes introuvables pour le bloc PSReadLine.'
        }
        $script:ReadLineBlock = [scriptblock]::Create(
            $script:ProfileSource.Substring($readLineStart, $readLineEnd - $readLineStart)
        )
    }

    It 'tolère posh-git absent sans tentative de chargement ou installation' {
        $__profileInteractive = $true
        Mock Get-Module { $null }
        Mock Import-Module { throw 'Import inattendu' }
        . $script:OptionalModuleBlock
        Should -Invoke Import-Module -Times 0 -Exactly
    }

    It 'ne réimporte pas posh-git déjà chargé' {
        $__profileInteractive = $true
        Mock Get-Module { [pscustomobject]@{ Name = 'posh-git' } }
        Mock Import-Module { throw 'Import inattendu' }
        . $script:OptionalModuleBlock
        Should -Invoke Import-Module -Times 0 -Exactly
        Should -Invoke Get-Module -Times 0 -Exactly -ParameterFilter { $ListAvailable }
    }

    It 'ne recherche aucun module facultatif en mode non interactif' {
        $__profileInteractive = $false
        Mock Get-Module { throw 'Recherche inattendue' }
        Mock Import-Module { throw 'Import inattendu' }
        . $script:OptionalModuleBlock
        Should -Invoke Get-Module -Times 0 -Exactly
        Should -Invoke Import-Module -Times 0 -Exactly
    }

    It 'tolère PSReadLine absent sans erreur de chargement' {
        $__profileInteractive = $true
        Mock Get-Module { $null }
        Mock Import-Module { throw 'Import inattendu' }
        . $script:ReadLineBlock
        Should -Invoke Import-Module -Times 0 -Exactly
    }
}

Describe 'Affichage de la version du profil' {
    BeforeAll {
        $displayCommands = @($script:ProfileAst.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.CommandAst] -and
            $node.GetCommandName() -eq 'Write-Information' -and
            $node.Extent.Text -match '\$PowerShellProfileVersion\b'
        }, $true))
        if ($displayCommands.Count -ne 1) {
            throw 'Un unique Write-Information affichant PowerShellProfileVersion est attendu.'
        }
        $script:VersionDisplayCommand = $displayCommands[0]

        $guardStatements = @($script:ProfileAst.EndBlock.Statements | Where-Object {
            $_ -is [System.Management.Automation.Language.IfStatementAst] -and
            $_.Extent.Text -match '-not\s+\$__profileInteractive' -and
            $_.Extent.Text -match '\breturn\b'
        })
        if ($guardStatements.Count -ne 1) {
            throw 'Un unique garde fail-fast non interactif est attendu.'
        }
        $script:NonInteractiveGuard = $guardStatements[0]
    }

    It 'affiche la version après le garde non interactif' {
        $script:VersionDisplayCommand.Extent.StartLineNumber |
            Should -BeGreaterThan $script:NonInteractiveGuard.Extent.EndLineNumber
    }

    It 'affiche systématiquement la version en mode interactif indépendamment du debug' {
        $script:VersionDisplayCommand.Extent.Text | Should -Match "'\{0\} v\{1\}'"
        $ancestor = $script:VersionDisplayCommand.Parent
        while ($null -ne $ancestor) {
            $ancestor | Should -Not -BeOfType ([System.Management.Automation.Language.IfStatementAst])
            $ancestor = $ancestor.Parent
        }
    }

    It 'affiche immédiatement les valeurs <AccountText>/<ElevationText> sous la version' -Skip:(-not $IsWindows) -ForEach @(
        @{ AccountAdmin = $false; IsShellElevated = $false; AccountText = 'false'; ElevationText = 'false' }
        @{ AccountAdmin = $true; IsShellElevated = $false; AccountText = 'true'; ElevationText = 'false' }
        @{ AccountAdmin = $true; IsShellElevated = $true; AccountText = 'true'; ElevationText = 'true' }
    ) {
        Mock Get-ShellAdminStatus {
            [pscustomobject]@{ AccountAdmin = $AccountAdmin; IsShellElevated = $IsShellElevated }
        }
        $statements = $script:ProfileAst.EndBlock.Statements
        $versionIndex = $statements.IndexOf($script:VersionDisplayCommand.Parent)
        $versionIndex | Should -BeGreaterOrEqual 0
        $bannerProbe = Join-Path $TestDrive 'profile-banner.ps1'
        Set-Content -LiteralPath $bannerProbe -Value @(
            '$PowerShellProfileVersion = ''1.0.1'''
            $statements[$versionIndex].Extent.Text
            $statements[$versionIndex + 1].Extent.Text
        )

        $banner = @(& $bannerProbe 6>&1)

        $banner.Count | Should -Be 3
        $banner[0].MessageData | Should -BeExactly 'profile-banner.ps1 v1.0.1'
        $banner[1].MessageData | Should -BeExactly "AccountAdmin: $AccountText"
        $banner[2].MessageData | Should -BeExactly "IsShellElevated: $ElevationText"
    }

    It 'conserve une version de publication SemVer stricte' {
        $script:ProfileSource | Should -Match "PowerShellProfileVersion'\s+-Value\s+'\d+\.\d+\.\d+'"
    }

    It 'réserve POWERSHELL_PROFILE_DEBUG au diagnostic du temps de chargement' {
        $debugBlocks = @($script:ProfileAst.EndBlock.Statements | Where-Object {
            $_ -is [System.Management.Automation.Language.IfStatementAst] -and
            $_.Extent.Text -match '\$env:POWERSHELL_PROFILE_DEBUG' -and
            $_.Extent.Text -match 'Profil PowerShell chargé en'
        })
        $debugBlocks.Count | Should -Be 1
        $debugBlocks[0].Extent.Text | Should -Not -Match '\$PowerShellProfileVersion\b'
    }
}

Describe 'Statut administrateur du shell' -Skip:(-not $IsWindows) {
    It 'renvoie deux booléens et peut être invoqué plusieurs fois' {
        $firstStatus = Get-ShellAdminStatus -ErrorAction Stop
        $secondStatus = Get-ShellAdminStatus -ErrorAction Stop

        $firstStatus.AccountAdmin | Should -BeOfType ([bool])
        $firstStatus.IsShellElevated | Should -BeOfType ([bool])
        $secondStatus.AccountAdmin | Should -Be $firstStatus.AccountAdmin
        $secondStatus.IsShellElevated | Should -Be $firstStatus.IsShellElevated
    }
}
