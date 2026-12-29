param(
    [string] $ProfilePath = (Join-Path (Split-Path $PSScriptRoot -Parent) 'Microsoft.PowerShell_profile.ps1')
)

if (-not (Test-Path -LiteralPath $ProfilePath -PathType Leaf)) { throw "Profil de test introuvable : $ProfilePath" }

BeforeAll {
    $script:ProfilePathUnderTest = (Resolve-Path -LiteralPath $ProfilePath).ProviderPath
    $tokens = $null
    $parseErrors = $null
    $script:ProfileAst = [System.Management.Automation.Language.Parser]::ParseFile(
        $script:ProfilePathUnderTest, [ref] $tokens, [ref] $parseErrors
    )
    if ($parseErrors.Count -gt 0) { throw "Profil invalide : $($parseErrors.Message -join ', ')" }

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
        $script:CaseProfile = Join-Path $caseDirectory 'Microsoft.PowerShell_profile.ps1'
        Set-Content -LiteralPath $script:CaseProfile -Value "function Get-ReloadProbe { 'nouveau' }" -Encoding utf8
    }

    It 'refuse un appel ordinaire qui ne pourrait pas persister les définitions' {
        { Import-PowerShellProfile -Path $script:CaseProfile } | Should -Throw '*dot-sourcing*'
    }

    It 'remplace effectivement une fonction avec . Import-PowerShellProfile' {
        function Get-ReloadProbe { 'ancien' }
        . Import-PowerShellProfile -Path $script:CaseProfile
        Get-ReloadProbe | Should -Be 'nouveau'
    }

    It 'charge le fichier validé malgré une commande homonyme (chemin <Form>)' -ForEach @(
        @{ Form = 'Microsoft.PowerShell_profile.ps1' }
        @{ Form = './Microsoft.PowerShell_profile.ps1' }
        @{ Form = 'absolu' }
    ) {
        Push-Location -LiteralPath $caseDirectory
        try {
            Set-Alias -Name 'Microsoft.PowerShell_profile.ps1' -Value Get-Date -Scope Local
            (Get-Command 'Microsoft.PowerShell_profile.ps1').CommandType | Should -Be Alias
            $requestedPath = if ($Form -eq 'absolu') { $script:CaseProfile } else { $Form }
            . Import-PowerShellProfile -Path $requestedPath
            Get-ReloadProbe | Should -Be 'nouveau'
        }
        finally { Pop-Location }
    }

    It 'conserve également les définitions du fichier local dans la portée appelante' {
        Set-Content -LiteralPath (Join-Path $caseDirectory 'Microsoft.PowerShell_profile.local.ps1') `
            -Value "function Get-LocalReloadProbe { 'local' }" -Encoding utf8
        # Le profil de production charge lui-même le local. La fixture reproduit ce contrat.
        Add-Content -LiteralPath $script:CaseProfile -Value '. (Join-Path $PSScriptRoot ''Microsoft.PowerShell_profile.local.ps1'')'
        . Import-PowerShellProfile -Path $script:CaseProfile
        Get-LocalReloadProbe | Should -Be 'local'
    }

    It 'refuse un fichier absent' {
        { . Import-PowerShellProfile -Path (Join-Path $caseDirectory 'absent.ps1') } | Should -Throw '*existe pas*'
    }

    It 'valide le fichier local avant toute exécution du principal' {
        $reloadMarker = 'intact'
        Set-Content -LiteralPath $script:CaseProfile -Value '$reloadMarker = ''modifié'''
        Set-Content -LiteralPath (Join-Path $caseDirectory 'Microsoft.PowerShell_profile.local.ps1') -Value 'function Broken {'
        { . Import-PowerShellProfile -Path $script:CaseProfile } | Should -Throw
        $reloadMarker | Should -Be 'intact'
    }

    It 'reste idempotent pour les définitions répétées' {
        . Import-PowerShellProfile -Path $script:CaseProfile
        . Import-PowerShellProfile -Path $script:CaseProfile
        Get-ReloadProbe | Should -Be 'nouveau'
    }
}

Describe 'Contrôle syntaxique sans exécution' -Tag 'PrePush' {
    BeforeEach {
        $caseDirectory = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $caseDirectory
        $script:CaseProfile = Join-Path $caseDirectory 'Microsoft.PowerShell_profile.ps1'
    }

    It 'accepte un fichier valide sans exécuter son contenu' {
        Set-Content -LiteralPath $script:CaseProfile -Value 'throw ''NE DOIT PAS ETRE EXECUTE'''
        Test-PowerShellProfile -Path $script:CaseProfile | Should -BeTrue
    }

    It 'retourne false pour une syntaxe invalide' {
        Set-Content -LiteralPath $script:CaseProfile -Value 'function Broken {'
        Test-PowerShellProfile -Path $script:CaseProfile -ErrorAction SilentlyContinue | Should -BeFalse
    }

    It 'inclut le local uniquement sur demande explicite' {
        Set-Content -LiteralPath $script:CaseProfile -Value '$x = 1'
        Set-Content -LiteralPath (Join-Path $caseDirectory 'Microsoft.PowerShell_profile.local.ps1') -Value 'function Broken {'
        Test-PowerShellProfile -Path $script:CaseProfile | Should -BeTrue
        Test-PowerShellProfile -Path $script:CaseProfile -IncludeLocal -ErrorAction SilentlyContinue | Should -BeFalse
    }

    It 'accepte un fichier local absent' {
        Set-Content -LiteralPath $script:CaseProfile -Value '$x = 1'
        Test-PowerShellProfile -Path $script:CaseProfile -IncludeLocal | Should -BeTrue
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

    It 'rapporte le code WinGet 0x8A150052 et la version observée sans présumer un verrou' {
        Mock Invoke-ProfileWinGetCommand { -1978335150 }
        { Invoke-ProfilePsmuxPackageMaintenance -Confirm:$false } |
            Should -Throw '*installation portable*0x8A150052*-1978335150*version attendue*1.2.3*1.2.2*'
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
        Update-FzfPrerequisite -WhatIf
        Update-ZoxidePrerequisite -WhatIf
        Update-PsmuxPrerequisite -WhatIf -Force -Repair
        Update-PowerShellPrerequisites -WhatIf -Force -Repair
        Invoke-ProfileWinGetPackageMaintenance -Name PowerShell -WhatIf
        Invoke-ProfileWinGetPackageMaintenance -Name Psmux -WhatIf -Force -Repair
        Should -Invoke Invoke-ProfileWinGetCommand -Times 0 -Exactly
        Should -Invoke Get-ProfileWinGetInstalledPackage -Times 0 -Exactly
        Should -Invoke Get-ProfileWinGetAvailableVersion -Times 0 -Exactly
    }

    It 'prépare WinGet une fois et réserve Force et Repair à psmux' {
        Mock Update-WinGetPrerequisite { }
        Mock Invoke-ProfileWinGetPackageMaintenance {
            if ($Name -ne 'Psmux' -and ($Force -or $Repair)) { throw "Option inattendue pour $Name" }
            $Name
        }
        Update-PowerShellPrerequisites -Force -Repair -Confirm:$false |
            Should -Be @('PowerShell', 'Fastfetch', 'Fzf', 'Zoxide', 'Psmux')
        Should -Invoke Update-WinGetPrerequisite -Times 1 -Exactly
        Should -Invoke Invoke-ProfileWinGetPackageMaintenance -Times 1 -Exactly -ParameterFilter {
            $Name -eq 'Psmux' -and $Force -and $Repair
        }
    }

    Context 'maintenance de <Tool>' -ForEach @(
        @{ Tool = 'Zoxide'; Id = 'ajeetdsouza.zoxide' }
        @{ Tool = 'Fzf'; Id = 'junegunn.fzf' }
    ) {
        BeforeEach {
            Mock Update-WinGetPrerequisite { }
            $script:ExpectedId = $Id
            $script:Package = $null
            Mock Get-ProfileWinGetInstalledPackage {
                if ($PackageId -cne $script:ExpectedId) { throw "Identifiant inattendu $PackageId" }
                $script:Package
            }
        }

        It 'installe uniquement le paquet demandé puis respecte une version à jour' {
            Mock Invoke-ProfileWinGetCommand { 0 }
            & "Update-${Tool}Prerequisite" -Confirm:$false
            Should -Invoke Update-WinGetPrerequisite -Times 1 -Exactly
            Should -Invoke Invoke-ProfileWinGetCommand -Times 1 -Exactly -ParameterFilter {
                $ArgumentList[0] -eq 'install' -and $ArgumentList[2] -ceq $script:ExpectedId -and
                $ArgumentList -contains '--exact' -and $ArgumentList -notcontains '--force'
            }
            $script:Package = [pscustomobject]@{ IsUpdateAvailable = $false; InstalledVersion = '1.0' }
            Invoke-ProfileWinGetPackageMaintenance -Name $Tool -Confirm:$false
            Should -Invoke Invoke-ProfileWinGetCommand -Times 1 -Exactly
        }

        It 'respecte les épinglages et signale les échecs et annulations' {
            $script:Package = [pscustomobject]@{ IsUpdateAvailable = $true }
            Mock Invoke-ProfileWinGetCommand { 17 }
            { Invoke-ProfileWinGetPackageMaintenance -Name $Tool -Confirm:$false } | Should -Throw '*code 17*'
            Should -Invoke Invoke-ProfileWinGetCommand -Times 1 -Exactly -ParameterFilter {
                $ArgumentList[0] -eq 'upgrade' -and $ArgumentList[2] -ceq $script:ExpectedId -and
                $ArgumentList -notcontains '--include-pinned'
            }
            Mock Invoke-ProfileWinGetCommand { $null }
            { Invoke-ProfileWinGetPackageMaintenance -Name $Tool -Confirm:$false } | Should -Throw '*annul*'
        }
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

Describe 'Sélection du module WinGet installé' {
    BeforeEach {
        $script:Candidate = [pscustomobject]@{
            Guid = 'e11157e2-cd24-4250-83b8-c6654ea4926a'
            RepositorySourceLocation = 'https://www.powershellgallery.com/api/v2'
            Path = 'module-fixture'
            Version = [version] '1.29.280'
        }
        $script:Exports = @{}
        foreach ($name in 'Get-WinGetPackage', 'Find-WinGetPackage', 'Repair-WinGetPackageManager') {
            $script:Exports[$name] = [pscustomobject]@{
                CommandType = 'Cmdlet'
                Source = 'Microsoft.WinGet.Client'
                Parameters = @{ Id = 1; Source = 1; MatchOption = 1; Force = 1; Latest = 1; ErrorAction = 1 }
            }
        }
        Mock Get-Module { $script:Candidate } -ParameterFilter { $Name -eq 'Microsoft.WinGet.Client' }
        Mock Import-Module { [pscustomobject]@{ ExportedCommands = $script:Exports } } -ParameterFilter { $Name -eq 'module-fixture' }
    }

    It 'réutilise une version compatible déjà installée' {
        (Get-ProfileWinGetClientModule).ExportedCommands.Count | Should -Be 3
    }

    It 'écarte une provenance différente avant import' {
        $script:Candidate.RepositorySourceLocation = 'https://example.invalid'
        Get-ProfileWinGetClientModule | Should -BeNullOrEmpty
        Should -Invoke Import-Module -Times 0 -Exactly -ParameterFilter { $Name -eq 'module-fixture' }
    }

    It 'écarte un export homonyme ou un paramètre absent (<_>)' -ForEach @('Provenance', 'Paramètre') {
        if ($_ -eq 'Provenance') { $script:Exports['Find-WinGetPackage'].Source = 'AutreModule' }
        else { $script:Exports['Get-WinGetPackage'].Parameters.Remove('MatchOption') }
        Get-ProfileWinGetClientModule | Should -BeNullOrEmpty
    }
}

Describe 'Vérification de la version WinGet après réparation' -Skip:(-not $IsWindows) {
    BeforeEach {
        $script:VersionProbe = Join-Path $TestDrive 'version probe.cmd'
        function Test-FixtureRepair {
            [CmdletBinding()]
            param([switch] $Force, [switch] $Latest)
            if (-not ($Force -and $Latest)) { throw 'Paramètres de réparation inattendus.' }
        }
        $script:RepairProbe = Get-Command -Name Test-FixtureRepair
        Mock Get-ProfileWinGetClientModule {
            [pscustomobject]@{ ExportedCommands = @{ 'Repair-WinGetPackageManager' = $script:RepairProbe } }
        }
        Mock Get-ProfileWinGetPath { $script:VersionProbe }
    }

    It 'installe la version de référence seulement si nécessaire puis vérifie ses exports' {
        Mock Get-ProfileWinGetClientModule { } -ParameterFilter { -not $RequiredVersion }
        Mock Get-PSRepository { [pscustomobject]@{ SourceLocation = 'https://www.powershellgallery.com/api/v2' } }
        Mock Get-PackageProvider { [pscustomobject]@{ Version = '1.0' } }
        Mock Install-Module { }
        Set-Content -LiteralPath $script:VersionProbe -Value @('@echo off', 'echo v1.2.3') -Encoding ascii
        Update-WinGetPrerequisite -Confirm:$false
        Should -Invoke Install-Module -Times 1 -Exactly -ParameterFilter {
            $Name -eq 'Microsoft.WinGet.Client' -and $RequiredVersion -eq '1.29.380' -and $Repository -eq 'PSGallery'
        }
        Should -Invoke Get-ProfileWinGetClientModule -Times 1 -Exactly -ParameterFilter { $RequiredVersion -eq '1.29.380' }
    }

    It 'refuse une sortie de version suivie du code natif 17' {
        Set-Content -LiteralPath $script:VersionProbe -Value @('@echo off', 'echo v1.2.3', 'exit /b 17') -Encoding ascii
        { Update-WinGetPrerequisite -Confirm:$false } | Should -Throw '*--version*code 17*'
    }

    It 'refuse un code zéro accompagné d''une sortie vide' {
        Set-Content -LiteralPath $script:VersionProbe -Value @('@echo off', 'exit /b 0') -Encoding ascii
        { Update-WinGetPrerequisite -Confirm:$false } | Should -Throw '*--version*version vide*'
    }

    It 'confirme la version retournée avec un code zéro' {
        Set-Content -LiteralPath $script:VersionProbe -Value @('@echo off', 'echo v1.2.3', 'exit /b 0') -Encoding ascii
        $messages = @(Update-WinGetPrerequisite -Confirm:$false -Verbose 4>&1)
        $messages[-1].Message | Should -Match 'déjà à jour \(v1\.2\.3\)'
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
        $script:NativeOutput = Join-Path $nativeCaseDirectory 'arguments.json'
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
            @('-NoProfile', '-NonInteractive', '-File', $nativeProbe, $script:NativeOutput) + $expected
        )
        $exitCode | Should -Be 23
        @(Get-Content -LiteralPath $script:NativeOutput -Raw | ConvertFrom-Json) | Should -Be $expected
    }

    It 'conserve les mêmes frontières d''arguments en mode visible' {
        $expected = @('avec espaces', 'dit "bonjour"', 'été', '', 'C:\avec espace\')
        $exitCode = Invoke-ProfileWinGetCommand -Confirm:$false -ArgumentList (
            @('-NoProfile', '-NonInteractive', '-File', $nativeProbe, $script:NativeOutput) + $expected
        )
        $exitCode | Should -Be 23
        @(Get-Content -LiteralPath $script:NativeOutput -Raw | ConvertFrom-Json) | Should -Be $expected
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
            @('-NoProfile', '-NonInteractive', '-File', $nativeProbe, $script:NativeOutput) + $expected
        )
        $exitCode | Should -Be 23
        @(Get-Content -LiteralPath $script:NativeOutput -Raw | ConvertFrom-Json) | Should -Be $expected
    }

    It 'termine le processus silencieux bloqué lorsque le pipeline est annulé' {
        $blockingProbe = Join-Path $nativeCaseDirectory 'blocking probe.ps1'
        @'
param($ReadyFile)
[System.IO.File]::WriteAllText("$ReadyFile.tmp", [string] $PID)
[System.IO.File]::Move("$ReadyFile.tmp", $ReadyFile)
Start-Sleep -Seconds 30
'@ | Set-Content -LiteralPath $blockingProbe -Encoding utf8
        $shell = [powershell]::Create()
        $child = $null
        try {
            $null = $shell.AddScript((Get-Command -Name Invoke-ProfileWinGetCommand).ScriptBlock.Ast.Parent.Extent.Text)
            $null = $shell.AddStatement().AddScript({
                param($probe, $readyFile)
                function Get-ProfileWinGetPath { (Get-Process -Id $PID).Path }
                Invoke-ProfileWinGetCommand -Quiet -Confirm:$false -ArgumentList @(
                    '-NoProfile', '-NonInteractive', '-File', $probe, $readyFile
                )
            }).AddArgument($blockingProbe).AddArgument($script:NativeOutput)
            $execution = $shell.BeginInvoke()
            $deadline = [Diagnostics.Stopwatch]::StartNew()
            while (-not [IO.File]::Exists($script:NativeOutput) -and -not $execution.IsCompleted -and
                $deadline.Elapsed.TotalSeconds -lt 15) {
                Start-Sleep -Milliseconds 50
            }
            $child = [Diagnostics.Process]::GetProcessById([int] (Get-Content -LiteralPath $script:NativeOutput -ErrorAction Stop))
            $stop = $shell.BeginStop($null, $null)
            $stop.AsyncWaitHandle.WaitOne(5000) | Should -BeTrue
            $shell.EndStop($stop)
            $child.WaitForExit(2000) | Should -BeTrue
        }
        finally {
            if ($null -ne $child) {
                if (-not $child.HasExited) { $child.Kill() }
                $child.Dispose()
            }
            $shell.Dispose()
        }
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
    It 'applique les cas communs de démarrage interactif au profil déployé seul' {
        $profileCopy = Join-Path $TestDrive 'Microsoft.PowerShell_profile.ps1'
        Copy-Item -LiteralPath $script:ProfilePathUnderTest -Destination $profileCopy
        $probe = Join-Path $PSScriptRoot 'Invoke-InteractiveStartupProbe.ps1'
        $output = & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File $probe `
            -Path $profileCopy -GuardName Test-ProfileInteractiveSession 2>&1
        $LASTEXITCODE | Should -Be 0 -Because "le banc de démarrage doit réussir ($output)"
    }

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
                    $__profileInteractive = 'valeur appelante'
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
                        KebAliasPresent = (Test-Path -LiteralPath Alias:\kb)
                        RepairKebAliasPresent = (Test-Path -LiteralPath Alias:\fixkb)
                        ProjectAliasPresent = (Test-Path -LiteralPath Alias:\cdp)
                        JumpAliasPresent = (Test-Path -LiteralPath Alias:\jump)
                        JpAliasPresent = (Test-Path -LiteralPath Alias:\jp)
                        ProfileVersionPresent = ($null -ne $ExecutionContext.SessionState.PSVariable.Get('PowerShellProfileVersion'))
                        GuardFunctionPresent = (Test-Path -LiteralPath Function:\Test-ProfileInteractiveSession)
                        ShellAdminCommandPresent = (Test-Path -LiteralPath Function:\Get-ShellAdminStatus)
                        GuardValue = $__profileInteractive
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
            $result[0].KebAliasPresent | Should -BeFalse
            $result[0].RepairKebAliasPresent | Should -BeFalse
            $result[0].ProjectAliasPresent | Should -BeFalse
            $result[0].JumpAliasPresent | Should -BeFalse
            $result[0].JpAliasPresent | Should -BeFalse
            $result[0].ProfileVersionPresent | Should -BeFalse
            $result[0].GuardFunctionPresent | Should -BeFalse
            $result[0].ShellAdminCommandPresent | Should -BeFalse
            $result[0].GuardValue | Should -BeExactly 'valeur appelante'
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

}

Describe 'Installation des alias Git' {
    BeforeEach {
        $script:PreviousGitConfig = $env:GIT_CONFIG_GLOBAL
        $env:GIT_CONFIG_GLOBAL = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
    }

    AfterEach {
        $env:GIT_CONFIG_GLOBAL = $script:PreviousGitConfig
    }

    It 'installe les douze définitions exactes et ne réécrit rien au second appel' {
        Install-GitAlias
        @(git config --global --list | Sort-Object) | Should -BeExactly @(
            'alias.amend=commit --amend --no-edit'
            'alias.br=branch'
            'alias.cm=commit -m'
            'alias.fp=fetch --prune'
            'alias.graph=log --graph --decorate --oneline --all'
            "alias.hist=log --graph --pretty=tformat:'%h%d %s | %an | %ar' --all"
            'alias.last=log -1 --stat'
            'alias.lg=log --color --graph --pretty=oneline --abbrev-commit --all'
            'alias.rb=rebase'
            'alias.st=status -sb'
            'alias.sw=switch'
            'alias.unstage=restore --staged .'
        )
        # Le verrou fait échouer toute tentative de réécriture.
        Set-Content -LiteralPath "$env:GIT_CONFIG_GLOBAL.lock" -Value ''
        Install-GitAlias -WarningAction Stop
    }

    It 'préserve un alias personnalisé et ajoute les autres' {
        git config --global alias.st 'status --short'
        Install-GitAlias -WarningVariable notices -WarningAction SilentlyContinue
        $notices | Should -HaveCount 1
        $notices[0].Message | Should -Match 'alias\.st'
        git config --global --get-all alias.st | Should -BeExactly 'status --short'
        git config --global --get alias.br | Should -BeExactly 'branch'
    }

    It 'ne crée aucun fichier en simulation' {
        Install-GitAlias -WhatIf
        $env:GIT_CONFIG_GLOBAL | Should -Not -Exist
    }

    It 'signale une configuration illisible sans la modifier' {
        Set-Content -LiteralPath $env:GIT_CONFIG_GLOBAL -Value '[section invalide'
        { Install-GitAlias 2>$null } | Should -Throw '*lecture*'
        Get-Content -LiteralPath $env:GIT_CONFIG_GLOBAL | Should -BeExactly '[section invalide'
    }

    It 'signale un échec d''écriture lorsque Git ne peut pas verrouiller le fichier' {
        Set-Content -LiteralPath "$env:GIT_CONFIG_GLOBAL.lock" -Value ''
        { Install-GitAlias 2>$null } | Should -Throw '*écriture*'
        $env:GIT_CONFIG_GLOBAL | Should -Not -Exist
    }
}

Describe 'Set-FavoriteLocation' {
    BeforeEach {
        $root = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $FavoriteLocations = @(
            [pscustomobject]@{ Id = 10; Alias = 'offline'; Path = "$root\absent" }
            [pscustomobject]@{ Id = 2; Alias = 'test2'; Path = $root }
        )
        $null = New-Item -ItemType Directory -Path $FavoriteLocations[1].Path
        Push-Location -LiteralPath $TestDrive
    }

    AfterEach { Pop-Location }

    It 'trie les numéros et accepte un nom alphanumérique sans tenir compte de la casse' {
        (Set-FavoriteLocation).Id | Should -Be @(2, 10)
        Set-FavoriteLocation -Name TEST2 | Should -BeNullOrEmpty
        $PWD.Path | Should -Be $root
    }

    It 'refuse le favori inconnu <Name> avec un rappel sans changer de dossier' -ForEach @(
        @{ Name = 'toto' }
        @{ Name = '9' }
        @{ Name = 'test*' }
        @{ Name = '..' }
    ) {
        { Set-FavoriteLocation -Name $Name } | Should -Throw "*inconnu*$Name*jump*jp*"
        $PWD.Path | Should -Be $TestDrive
    }

    It 'refuse les doublons et les entrées ambiguës ou invalides (<Field> = <Value>)' -ForEach @(
        @{ Field = 'Id'; Value = 2 }
        @{ Field = 'Id'; Value = 0 }
        @{ Field = 'Alias'; Value = 'TEST2' }
        @{ Field = 'Alias'; Value = '3' }
        @{ Field = 'Alias'; Value = 'a-b' }
        @{ Field = 'Path'; Value = '..' }
    ) {
        $FavoriteLocations[0].$Field = $Value
        { Set-FavoriteLocation } | Should -Throw '*Configuration des favoris*'
        { Set-FavoriteLocation -Name 2 } | Should -Throw '*Configuration des favoris*'
        $PWD.Path | Should -Be $TestDrive
    }

    It 'signale un dossier absent ou un fichier sans créer de dossier ni se déplacer' {
        $path = $FavoriteLocations[0].Path
        { Set-FavoriteLocation -Name offline } | Should -Throw "*$path*"
        Test-Path -LiteralPath $path | Should -BeFalse
        $null = New-Item -ItemType File -Path $path
        { Set-FavoriteLocation -Name 10 } | Should -Throw "*$path*"
        $PWD.Path | Should -Be $TestDrive
    }

    It 'laisse la liste et les autres favoris disponibles si un lecteur est déconnecté' {
        Mock Set-Location { throw [System.Management.Automation.DriveNotFoundException]::new() } -ParameterFilter {
            $LiteralPath -eq "$root\absent"
        }
        (Set-FavoriteLocation).Count | Should -Be 2
        { Set-FavoriteLocation -Name 10 } | Should -Throw '*absent*'
        $PWD.Path | Should -Be $TestDrive
        Set-FavoriteLocation -Name 2
        $PWD.Path | Should -Be $root
    }

    It 'respecte WhatIf sans changer de dossier' {
        Set-FavoriteLocation -Name 2 -WhatIf
        $PWD.Path | Should -Be $TestDrive
    }
}

Describe 'Set-ProjectLocation' {
    BeforeEach {
        $root = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $PsmuxWorkspace = @{ CodexWorkspacePath = $root }
        $null = New-Item -ItemType Directory -Path $PsmuxWorkspace.CodexWorkspacePath
        Push-Location -LiteralPath $TestDrive
    }

    AfterEach { Pop-Location }

    It 'refuse la destination "<Name>" sans changer de dossier' -ForEach @(
        @{ Name = '.' }
        @{ Name = '..' }
        @{ Name = '.. ' }
        @{ Name = ' ' }
        @{ Name = 'parent/enfant' }
        @{ Name = 'parent\enfant' }
        @{ Name = 'C:\autre' }
        @{ Name = 'C:autre' }
    ) {
        { Set-ProjectLocation -Name $Name } | Should -Throw '*nom de projet*'
        $PWD.Path | Should -Be $TestDrive
    }

    It 'refuse un fichier ou un projet absent sans créer de dossier' {
        $null = New-Item -ItemType File -Path (Join-Path -Path $root -ChildPath 'fichier')
        { Set-ProjectLocation -Name 'fichier' } | Should -Throw '*fichier*'
        { Set-ProjectLocation -Name 'absent' } | Should -Throw '*absent*'
        Test-Path -LiteralPath (Join-Path -Path $root -ChildPath 'absent') | Should -BeFalse
        $PWD.Path | Should -Be $TestDrive
    }

    It 'conserve le dossier courant si la racine est absente ou non configurée' {
        $PsmuxWorkspace.CodexWorkspacePath = Join-Path -Path $root -ChildPath 'absente'
        { Set-ProjectLocation } | Should -Throw '*absente*'
        $PsmuxWorkspace.CodexWorkspacePath = '.'
        { Set-ProjectLocation } | Should -Throw '*CodexWorkspacePath*'
        $PsmuxWorkspace = $null
        { Set-ProjectLocation } | Should -Throw '*CodexWorkspacePath*'
        $PWD.Path | Should -Be $TestDrive
    }

    It 'respecte WhatIf sans changer de dossier' {
        Set-ProjectLocation -WhatIf
        $PWD.Path | Should -Be $TestDrive
    }
}

Describe 'Backup-File' {
    BeforeEach {
        $directory = Join-Path -Path $TestDrive -ChildPath ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $directory
        $source = Join-Path -Path $directory -ChildPath '.bashrc'
        $script:BackupPath = "$source.2026-11-06.11-58-01.backup"
        [IO.File]::WriteAllBytes($source, [byte[]]@(0, 10, 128, 255))
        Mock Get-Date { [datetime]::new(2026, 11, 6, 11, 58, 1) }
        Mock Read-Host { throw 'Confirmation inattendue' }
    }

    It 'copie les octets sans modifier la source et renvoie le seul chemin absolu' {
        $original = (Get-FileHash -LiteralPath $source).Hash
        Push-Location -LiteralPath $directory
        try {
            $result = Backup-File -LiteralPath '.bashrc'
        }
        finally { Pop-Location }

        $result | Should -BeOfType [string]
        $result | Should -Be $script:BackupPath
        [IO.Path]::GetFileName($result) | Should -BeExactly '.bashrc.2026-11-06.11-58-01.backup'
        (Get-FileHash -LiteralPath $script:BackupPath).Hash | Should -BeExactly $original
        (Get-FileHash -LiteralPath $source).Hash | Should -BeExactly $original
        Should -Invoke Read-Host -Times 0 -Exactly
    }

    It 'conserve les espaces, les crochets et les extensions du nom' {
        $path = Join-Path -Path $directory -ChildPath 'archive [1].tar.gz'
        [IO.File]::WriteAllText($path, 'contenu')
        Backup-File -LiteralPath $path | Should -BeExactly "$path.2026-11-06.11-58-01.backup"
        [IO.File]::ReadAllText("$path.2026-11-06.11-58-01.backup") | Should -BeExactly 'contenu'
    }

    It 'remplace la copie uniquement après Y majuscule' {
        [IO.File]::WriteAllText($script:BackupPath, 'ancienne')
        Mock Read-Host { 'Y' }
        Backup-File -LiteralPath $source | Should -BeExactly $script:BackupPath
        Should -Invoke Read-Host -Times 1 -Exactly -ParameterFilter { $Prompt.Contains($script:BackupPath) }
        $original = (Get-FileHash -LiteralPath $source).Hash
        (Get-FileHash -LiteralPath $script:BackupPath).Hash | Should -BeExactly $original
    }

    It 'conserve la copie sans renvoyer de chemin pour la réponse "<Answer>"' -ForEach @(
        @{ Answer = 'y' }
        @{ Answer = '' }
        @{ Answer = 'N' }
        @{ Answer = 'Yes' }
        @{ Answer = 'Y ' }
        @{ Answer = "Y$([char]0x200B)" }
    ) {
        [IO.File]::WriteAllText($script:BackupPath, 'ancienne')
        Mock Read-Host { $Answer }
        Backup-File -LiteralPath $source | Should -BeNullOrEmpty
        Should -Invoke Read-Host -Times 1 -Exactly
        [IO.File]::ReadAllText($script:BackupPath) | Should -BeExactly 'ancienne'
    }

    It 'conserve la copie si la console ne permet pas de répondre' {
        [IO.File]::WriteAllText($script:BackupPath, 'ancienne')
        Backup-File -LiteralPath $source | Should -BeNullOrEmpty
        Should -Invoke Read-Host -Times 1 -Exactly
        [IO.File]::ReadAllText($script:BackupPath) | Should -BeExactly 'ancienne'
    }

    It 'refuse un chemin absent et un répertoire' {
        { Backup-File -LiteralPath "$source.inexistant" } | Should -Throw
        { Backup-File -LiteralPath $directory } | Should -Throw '*fichier*'
        Should -Invoke Read-Host -Times 0 -Exactly
    }

    It 'ne dépose rien dans un dossier portant le nom de la sauvegarde' {
        $null = New-Item -ItemType Directory -Path $script:BackupPath
        { Backup-File -LiteralPath $source } | Should -Throw
        Get-ChildItem -LiteralPath $script:BackupPath -Force | Should -BeNullOrEmpty
    }

    It 'respecte WhatIf sans créer la copie' {
        Backup-File -LiteralPath $source -WhatIf | Should -BeNullOrEmpty
        Test-Path -LiteralPath $script:BackupPath | Should -BeFalse
    }
}

Describe 'Démarrage du profil interactif complet' {
    BeforeEach {
        $caseDirectory = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $caseDirectory
        $fixtureProfile = Join-Path $caseDirectory 'Microsoft.PowerShell_profile.ps1'
        Copy-Item -LiteralPath $script:ProfilePathUnderTest -Destination $fixtureProfile
        $script:FixtureLocalProfile = Join-Path $caseDirectory 'Microsoft.PowerShell_profile.local.ps1'
        $script:FixtureCompanion = Join-Path $caseDirectory 'Initialize-PsmuxWorkspace.ps1'
        Set-Content -LiteralPath $script:FixtureCompanion -Value 'param([hashtable] $Workspace)'
        $shell = [powershell]::Create()
        $shell.Runspace.SessionStateProxy.SetVariable('fixtureProfile', $fixtureProfile)
        $shell.Runspace.SessionStateProxy.SetVariable('moduleQueries', [Collections.Generic.List[string]]::new())
        $shell.Runspace.SessionStateProxy.SetVariable('muxQueries', [Collections.Generic.List[string]]::new())
        $shell.Runspace.SessionStateProxy.SetVariable('admin', $false)
        $shell.Runspace.SessionStateProxy.SetVariable('elevated', $false)
        $savedEnvironment = @{}
        foreach ($name in @('TMUX', 'PSMUX_ACTIVE', 'PSMUX_SESSION', 'POWERSHELL_PROFILE_DEBUG', 'EDITOR', 'VISUAL', 'PSModulePath')) {
            $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
        }
        $env:TMUX = $env:PSMUX_ACTIVE = $env:PSMUX_SESSION = $env:POWERSHELL_PROFILE_DEBUG = $null
        $env:EDITOR = $env:VISUAL = 'éditeur de test'
        # Seuls les modules factices et les modules fournis par PowerShell sont visibles.
        $env:PSModulePath = $caseDirectory + [IO.Path]::PathSeparator + (Join-Path $PSHOME 'Modules')
        $null = $shell.AddScript({
            $ErrorActionPreference = 'Stop'
            function Test-FixtureInteractive { $true }
            function Get-FixtureAdminStatus { [pscustomobject]@{ AccountAdmin = $admin; IsShellElevated = $elevated } }
            function Initialize-FixtureEncoding { }
            function Get-FixtureCommand {
                [CmdletBinding()]
                param([string] $Name, [string] $CommandType, [switch] $ListImported)
                if ($Name -eq 'z*') {
                    Microsoft.PowerShell.Core\Get-Command -Name 'z*' -CommandType Alias, Function -ListImported
                    if ($fixtureExecutable) { [pscustomobject]@{ CommandType = 'Application'; Name = 'zi.exe' } }
                    return
                }
                if ($Name -in 'zoxide.exe', 'zoxide', 'fzf.exe') {
                    if ($Name -ne 'fzf.exe' -and $fixtureZoxide) {
                        [pscustomobject]@{ CommandType = 'Application'; Source = $fixtureZoxide }
                    }
                    return
                }
                if ($Name -eq 'psmux') {
                    $muxQueries.Add($Name)
                    if (-not $missingPsmux) { [pscustomobject]@{ CommandType = 'Application' } }
                    return
                }
                Microsoft.PowerShell.Core\Get-Command @PSBoundParameters
            }
            Set-Alias -Name Get-Command -Value Get-FixtureCommand
            Set-Alias -Name Test-ProfileInteractiveSession -Value Test-FixtureInteractive
            Set-Alias -Name Get-ShellAdminStatus -Value Get-FixtureAdminStatus
            Set-Alias -Name Initialize-ProfileEncoding -Value Initialize-FixtureEncoding
            function Get-FixtureModule {
                [CmdletBinding()]
                param([string] $Name, [switch] $ListAvailable)
                $moduleQueries.Add("$Name/$ListAvailable")
                if ($ListAvailable) {
                    $fixtureDirectory = Split-Path -Parent $fixtureProfile
                    Microsoft.PowerShell.Core\Get-Module @PSBoundParameters | Where-Object {
                        $_.ModuleBase.StartsWith($fixtureDirectory + [IO.Path]::DirectorySeparatorChar)
                    }
                }
                else { Microsoft.PowerShell.Core\Get-Module @PSBoundParameters }
            }
            Set-Alias -Name Get-Module -Value Get-FixtureModule
        }).Invoke()
        $shell.Commands.Clear()
    }

    AfterEach {
        $shell.Dispose()
        foreach ($name in $savedEnvironment.Keys) {
            [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name])
        }
    }

    It 'active zoxide une fois après le profil local et conserve cd et le code de sortie' {
        $env:PSMUX_ACTIVE = '1'
        Set-Content -LiteralPath $script:FixtureLocalProfile -Value 'function prompt { "local" }'
        $null = $shell.AddScript({
            Set-Variable -Name LASTEXITCODE -Value 42 -Scope Global
            $counts = @{ Starts = 0 }
            Set-Variable -Name fixtureZoxide -Value {
                $counts.Starts++
                if ("$args" -ne 'init powershell' -or (prompt) -ne 'local') { throw 'Initialisation invalide' }
                Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global
                'Set-Alias -Name z -Value __zoxide_z -Scope Global'
                'Set-Alias -Name zi -Value __zoxide_zi -Scope Global'
                '$global:__zoxide_hooked = 1'
            }
            . $fixtureProfile
            . Import-PowerShellProfile -Path $fixtureProfile
            $counts.Starts
            (Get-Alias -Name cd).Definition
            (Get-Alias -Name z).Definition
            (Get-Alias -Name zi).Definition
            $LASTEXITCODE
        })
        @($shell.Invoke()) | Should -Be @(1, 'Set-Location', '__zoxide_z', '__zoxide_zi', 42)
        $shell.Streams.Warning | Should -BeNullOrEmpty
        $shell.Streams.Error | Should -BeNullOrEmpty
    }

    It 'isole un échec zoxide (<Case>) sans écraser les commandes existantes' -ForEach @(
        @{ Case = 'code'; Code = 3; Output = 'Set-Alias -Name z -Value Get-Date -Scope Global' }
        @{ Case = 'vide'; Code = 0; Output = ' ' }
        @{ Case = 'syntaxe'; Code = 0; Output = 'function privé {' }
        @{ Case = 'conflit'; Code = 0; Output = 'Set-Alias -Name z -Value Get-Date -Scope Global -Force' }
        @{ Case = 'exécutable'; Code = 0; Output = 'Set-Alias -Name z -Value Get-Date -Scope Global' }
    ) {
        $shell.Runspace.SessionStateProxy.SetVariable('fixtureExecutable', ($Case -eq 'exécutable'))
        $shell.Runspace.SessionStateProxy.SetVariable('fixtureCode', $Code)
        $shell.Runspace.SessionStateProxy.SetVariable('fixtureOutput', $Output)
        $null = $shell.AddScript({
            param($caseName)
            if ($caseName -eq 'conflit') { Set-Alias -Name z -Value Get-Location }
            Set-Variable -Name fixtureZoxide -Value {
                Set-Variable -Name LASTEXITCODE -Value $fixtureCode -Scope Global
                $fixtureOutput
            }
            . $fixtureProfile
            (Get-Alias -Name cd).Definition
            if (Test-Path -LiteralPath Alias:\z) { (Get-Alias -Name z).Definition }
        }).AddArgument($Case)
        $expected = @('Set-Location')
        if ($Case -eq 'conflit') { $expected += 'Get-Location' }
        @($shell.Invoke()) | Should -Be $expected
        $shell.Streams.Warning | Should -HaveCount 1
        $shell.Streams.Warning[0].Message | Should -Match 'zoxide'
        $shell.Streams.Warning[0].Message | Should -Not -Match 'privé'
        $shell.Streams.Error | Should -BeNullOrEmpty
    }

    It 'charge et recharge les raccourcis interactifs' {
        $null = $shell.AddScript({
            $names = 'g', 'up', 'cx', 'wg', 'pyt', 'cdp', 'jump', 'jp'
            . $fixtureProfile
            foreach ($name in $names) {
                (Get-Alias -Name $name).Definition
                Remove-Alias -Name $name
            }
            . Import-PowerShellProfile -Path $fixtureProfile
            foreach ($name in $names) { (Get-Alias -Name $name).Definition }
        })
        $targets = 'git', 'cd..', 'codex', 'winget', 'python', 'Set-ProjectLocation',
            'Set-FavoriteLocation', 'Set-FavoriteLocation'
        @($shell.Invoke()) | Should -BeExactly ($targets + $targets)
        $shell.Streams.Error | Should -BeNullOrEmpty
    }

    It 'liste les cinq favoris et les rejoint par nom et numéro avec <Command>' -ForEach @(
        @{ Command = 'jump' }
        @{ Command = 'jp' }
    ) {
        $names = 'todo', 'temp', 'drive', 'grade', 'jd'
        $favorites = for ($i = 1; $i -le $names.Count; $i++) {
            $path = Join-Path -Path $caseDirectory -ChildPath "favori [$i]"
            $null = New-Item -ItemType Directory -Path $path
            [pscustomobject]@{ Id = $i; Alias = $names[$i - 1]; Path = $path }
        }
        Set-Content -LiteralPath $script:FixtureLocalProfile -Value '$FavoriteLocations = $entries'
        $null = $shell.AddScript({
            param($command, $entries, $start)
            . $fixtureProfile
            Set-Location -LiteralPath $start
            $list = @(& $command)
            $afterList = $PWD.Path
            $visited = foreach ($entry in $entries) {
                foreach ($key in $entry.Alias, $entry.Id) {
                    Set-Location -LiteralPath $start
                    & $command $key
                    $PWD.Path
                }
            }
            [pscustomobject]@{ List = $list; AfterList = $afterList; Visited = $visited }
        }).AddArgument($Command).AddArgument($favorites).AddArgument($caseDirectory)
        $result = $shell.Invoke()[0]
        $shell.Streams.Error | Should -BeNullOrEmpty
        $result.List[0].PSObject.Properties.Name | Should -BeExactly @('Id', 'Alias', 'Path')
        $result.List.Id | Should -Be @(1..5)
        $result.List.Alias | Should -BeExactly $names
        $result.List.Path | Should -Be $favorites.Path
        $result.AfterList | Should -Be $caseDirectory
        $expected = foreach ($entry in $favorites) { $entry.Path, $entry.Path }
        $result.Visited | Should -Be $expected
    }

    It 'oublie les favoris si le fichier local disparaît au rechargement' {
        Set-Content -LiteralPath $script:FixtureLocalProfile -Value @'
$FavoriteLocations = @([pscustomobject]@{ Id = 1; Alias = 'test'; Path = $PSScriptRoot })
'@
        $null = $shell.AddScript({
            param($localPath)
            . $fixtureProfile
            (jp).Alias
            Remove-Item -LiteralPath $localPath
            . Import-PowerShellProfile -Path $fixtureProfile
            try { jump 1 } catch { $_.Exception.Message }
        }).AddArgument($script:FixtureLocalProfile)
        $result = @($shell.Invoke())
        $shell.Streams.Error | Should -BeNullOrEmpty
        $result[0] | Should -BeExactly 'test'
        $result[1] | Should -Match 'Aucun favori'
    }

    It 'navigue avec cdp et up depuis plusieurs dossiers et relit la racine locale' {
        $settings = '$PsmuxWorkspace = @{ CodexWorkspacePath = $PSScriptRoot }'
        Set-Content -LiteralPath $script:FixtureLocalProfile -Value $settings
        $project = Join-Path -Path $caseDirectory -ChildPath 'projet [1]'
        $null = New-Item -ItemType Directory -Path $project
        $null = $shell.AddScript({
            . $fixtureProfile
            cdp 'projet [1]'
            $PWD.Path
            up
            $PWD.Path
            cdp 'projet [1]'
            cdp
            $PWD.Path
            $PsmuxWorkspace.CodexWorkspacePath = Split-Path -Path $PWD.Path -Parent
            cdp
            $PWD.Path
        })
        @($shell.Invoke()) | Should -Be @($project, $caseDirectory, $caseDirectory, $TestDrive)
        $shell.Streams.Error | Should -BeNullOrEmpty
    }

    It 'charge et recharge bkp et accepte un chemin positionnel' {
        $null = $shell.AddScript({
            . $fixtureProfile
            (Get-Alias -Name bkp).Definition
            Remove-Alias -Name bkp
            . Import-PowerShellProfile -Path $fixtureProfile
            (Get-Alias -Name bkp).Definition
            bkp $fixtureProfile
        })
        $result = @($shell.Invoke())
        $shell.Streams.Error | Should -BeNullOrEmpty
        $result.Count | Should -Be 3
        $result[0..1] | Should -Be @('Backup-File', 'Backup-File')
        $expectedHash = (Get-FileHash -LiteralPath $fixtureProfile).Hash
        (Get-FileHash -LiteralPath $result[2]).Hash | Should -BeExactly $expectedHash
    }

    It 'charge et recharge sdw sans arrêt et transmet uniquement les arguments prévus à la demande' {
        $savedEnvironment['PATH'] = $env:PATH
        $env:PATH = $caseDirectory
        $null = $shell.AddScript({
            $shutdownCalls = [Collections.Generic.List[object]]::new()
            function Invoke-FixtureShutdown { $shutdownCalls.Add($args) }
            Set-Alias -Name shutdown.exe -Value Invoke-FixtureShutdown -Option Constant
            . $fixtureProfile
            (Get-Alias -Name sdw).Definition
            . Import-PowerShellProfile -Path $fixtureProfile
            (Get-Alias -Name sdw).Definition
            sdw -WhatIf
            $shutdownCalls.Count
            sdw
            $shutdownCalls.Count
            $shutdownCalls[0]
        })
        $shell.Invoke() | Should -BeExactly @('Stop-LocalComputer', 'Stop-LocalComputer', 0, 1, '/s', '/t', 0)
        $shell.Streams.Error | Should -BeNullOrEmpty
    }

    Context 'Alias kb' {
        BeforeEach {
            $stub = Join-Path $caseDirectory 'keb.ps1'
            Set-Content -LiteralPath $stub -Value @'
$kebCalls.Add([pscustomobject]@{ Arguments = $args; Directory = $PWD.Path })
'sortie keb'
exit $kebStatus
'@
            $shell.Runspace.SessionStateProxy.SetVariable('kebCalls', [Collections.Generic.List[object]]::new())
            $null = $shell.AddScript({
                param($stub)
                Set-Alias -Name keb -Value $stub
                . $fixtureProfile
            }).AddArgument($stub).Invoke()
            $shell.Commands.Clear()
        }

        It 'enregistre et recharge kb sans lancer keb' {
            $null = $shell.AddScript({
                (Get-Alias -Name kb).Definition
                . Import-PowerShellProfile -Path $fixtureProfile
                (Get-Alias -Name kb).Definition
                $kebCalls.Count
            })
            @($shell.Invoke()) | Should -Be @('Invoke-KebCurrentDirectory', 'Invoke-KebCurrentDirectory', 0)
            $shell.Streams.Error | Should -BeNullOrEmpty
        }

        It 'transmet les arguments exacts depuis le dossier courant et conserve le code <Status>' -ForEach @(
            @{ Status = 0; Preview = $false }
            @{ Status = 1; Preview = $false }
            @{ Status = 2; Preview = $true }
        ) {
            $shell.Runspace.SessionStateProxy.SetVariable('kebStatus', $Status)
            $null = $shell.AddScript({
                param($directory, $preview)
                Set-Location -LiteralPath $directory
                if ($preview) { kb -n } else { kb }
                $LASTEXITCODE
                $kebCalls.Count
                $kebCalls[0]
            }).AddArgument($caseDirectory).AddArgument($Preview)
            $result = @($shell.Invoke())
            $shell.Streams.Error | Should -BeNullOrEmpty
            $result[0] | Should -BeExactly 'sortie keb'
            $result[1] | Should -Be $Status
            $result[2] | Should -Be 1
            $result[3].Directory | Should -Be $caseDirectory
            $expected = if ($Preview) { @('-n', '-r', '-d', '--ascii', '.') } else { @('-r', '-d', '--ascii', '.') }
            $result[3].Arguments | Should -BeExactly $expected
        }

        It 'refuse <Call> sans lancer keb' -ForEach @(
            @{ Call = { kb chemin } }
            @{ Call = { kb --force } }
            @{ Call = { kb --dry-run } }
            @{ Call = { kb -n -n } }
            @{ Call = { kb -n chemin } }
            @{ Call = { kb -n:$false } }
            @{ Call = { kb -Verbose } }
            @{ Call = { kb -N } }
        ) {
            $null = $shell.AddScript($Call.ToString())
            { $shell.Invoke() } | Should -Throw '*kb*kb -n*'
            $shell.Runspace.SessionStateProxy.GetVariable('kebCalls').Count | Should -Be 0
        }

        It 'se recharge sans keb et signale son absence uniquement à l''appel' {
            $savedEnvironment['PATH'] = $env:PATH
            $env:PATH = ''
            $null = $shell.AddScript({
                Remove-Alias -Name keb
                . Import-PowerShellProfile -Path $fixtureProfile
                try { kb -n }
                catch [System.Management.Automation.CommandNotFoundException] { $_.Exception.CommandName }
            })
            @($shell.Invoke()) | Should -Be @('keb')
            $shell.Streams.Error | Should -BeNullOrEmpty
        }
    }

    Context 'Alias fixkb' {
        BeforeEach {
            $stub = Join-Path $caseDirectory 'npm.ps1'
            Set-Content -LiteralPath $stub -Value @'
$npmCalls.Add([pscustomobject]@{ Arguments = $args; ModulePath = $env:PSModulePath })
exit $npmStatus
'@
            $shell.Runspace.SessionStateProxy.SetVariable('npmCalls', [Collections.Generic.List[object]]::new())
            $null = $shell.AddScript({
                param($stub)
                Set-Alias -Name npm -Value $stub
                Set-Alias -Name keb -Value $stub
                . $fixtureProfile
            }).AddArgument($stub).Invoke()
            $shell.Commands.Clear()
        }

        It 'charge et recharge fixkb sans lancer npm ou keb, même en simulation' {
            $null = $shell.AddScript({
                (Get-Alias -Name fixkb).Definition
                . Import-PowerShellProfile -Path $fixtureProfile
                (Get-Alias -Name fixkb).Definition
                fixkb -WhatIf
                $npmCalls.Count
            })
            @($shell.Invoke()) | Should -Be @('Repair-Keb', 'Repair-Keb', 0)
            $shell.Streams.Error | Should -BeNullOrEmpty
        }

        It 'reconstruit uniquement @frycz/keb et restaure PSModulePath après le code <Status>' -ForEach @(
            @{ Status = 0 }
            @{ Status = 7 }
        ) {
            $before = $env:PSModulePath
            $shell.Runspace.SessionStateProxy.SetVariable('npmStatus', $Status)
            $null = $shell.AddScript({ fixkb })
            if ($Status -eq 0) {
                $null = $shell.Invoke()
                $shell.Streams.Error | Should -BeNullOrEmpty
            }
            else {
                { $shell.Invoke() } | Should -Throw '*La réparation npm a échoué : code 7.*'
            }
            $calls = $shell.Runspace.SessionStateProxy.GetVariable('npmCalls')
            $calls.Count | Should -Be 1
            ($null -eq $calls[0].ModulePath) | Should -BeTrue
            $calls[0].Arguments | Should -BeExactly @(
                'rebuild', '--global', '@frycz/keb', '--allow-scripts=@frycz/keb',
                '--ignore-scripts=false', '--foreground-scripts'
            )
            $env:PSModulePath | Should -BeExactly $before
        }

        It 'restaure PSModulePath si npm est introuvable' {
            $before = $env:PSModulePath
            $savedEnvironment['PATH'] = $env:PATH
            $env:PATH = ''
            $null = $shell.AddScript({
                Remove-Alias -Name npm
                try { fixkb }
                catch [System.Management.Automation.CommandNotFoundException] { $_.Exception.CommandName }
            })
            @($shell.Invoke()) | Should -Be @('npm')
            $env:PSModulePath | Should -BeExactly $before
        }
    }

    It 'initialise les deux portées identiques une fois et permet le rechargement explicite' {
        Copy-Item -LiteralPath $fixtureProfile -Destination (Join-Path $caseDirectory 'profile.ps1')
        Set-Content -LiteralPath $script:FixtureLocalProfile -Value '$startupCounts.Local++'
        $shell.Runspace.SessionStateProxy.SetVariable('PROFILE', [pscustomobject]@{
            CurrentUserCurrentHost = $fixtureProfile
            CurrentUserAllHosts = Join-Path $caseDirectory 'profile.ps1'
        })
        $null = $shell.AddScript({
            $startupCounts = @{ Local = 0; Attach = 0 }
            function Invoke-FixtureAttach { $startupCounts.Attach++ }
            Set-Alias -Name Start-PsmuxWorkspace -Value Invoke-FixtureAttach
            . $PROFILE.CurrentUserAllHosts
            . $PROFILE.CurrentUserCurrentHost
            "$($startupCounts.Local)/$($startupCounts.Attach)"
            . Import-PowerShellProfile
            "$($startupCounts.Local)/$($startupCounts.Attach)"
        })
        @($shell.Invoke()) | Should -Be @('1/1', '2/2')
        $shell.Streams.Error.Count | Should -Be 0
    }

    It 'conserve les variables homonymes et les définitions du profil local après deux chargements' {
        Set-Content -LiteralPath $script:FixtureLocalProfile -Value "function Get-LocalSetting { 'personnel' }"
        $null = $shell.AddScript({
            $names = @(
                'codeCommand', 'defaultEditor', 'markdownColor', 'profileModules', 'moduleName', 'localProfilePath',
                '__profileInteractive', '__profileLoadTimer', 'psReadLineModule', 'psReadLineAlreadyLoaded',
                'configurePredictions', 'setOptionCommand', 'psReadLineOptions', 'supportsVirtualTerminal'
            )
            foreach ($name in $names) { New-Variable -Name $name -Value $name -Option ReadOnly }
            . $fixtureProfile
            . Import-PowerShellProfile -Path $fixtureProfile
            foreach ($name in $names) {
                if ((Get-Variable -Name $name -ValueOnly) -ne $name) { throw "Variable modifiée : $name" }
            }
            Get-LocalSetting
        })
        @($shell.Invoke()) | Should -Be @('personnel')
        $shell.Streams.Error | Should -BeNullOrEmpty
        $shell.Streams.Warning | Should -BeNullOrEmpty
    }

    It 'affiche la version du fichier devant le statut <Admin>/<Elevated>, même après une ancienne constante' -ForEach @(
        @{ Admin = $false; Elevated = $false }
        @{ Admin = $true; Elevated = $false }
        @{ Admin = $true; Elevated = $true }
    ) {
        $shell.Runspace.SessionStateProxy.SetVariable('admin', $Admin)
        $shell.Runspace.SessionStateProxy.SetVariable('elevated', $Elevated)
        $null = $shell.AddScript({
            New-Variable -Name PowerShellProfileVersion -Value '0.1.0' -Option Constant
            . $fixtureProfile
        }).Invoke()
        $shell.Streams.Error | Should -BeNullOrEmpty
        $messages = @($shell.Streams.Information | ForEach-Object MessageData)
        $messages[0] | Should -Match '^Microsoft\.PowerShell_profile\.ps1 v\d+\.\d+\.\d+$'
        $messages[0] | Should -Not -Match ' v0\.1\.0$'
        if ($IsWindows) {
            $messages | Should -HaveCount 3
            $messages[1] | Should -BeExactly "AccountAdmin: $($Admin.ToString().ToLowerInvariant())"
            $messages[2] | Should -BeExactly "IsShellElevated: $($Elevated.ToString().ToLowerInvariant())"
        }
        else { $messages | Should -HaveCount 1 }
    }

    It 'conserve la version et les fonctions sans bannière ni calcul des droits dans psmux (<Marker>)' -ForEach @(
        @{ Marker = 'PSMUX_ACTIVE'; Value = '1' }
        @{ Marker = 'PSMUX_SESSION'; Value = 'main' }
        @{ Marker = 'TMUX'; Value = 'psmux,123,0' }
    ) {
        [Environment]::SetEnvironmentVariable($Marker, $Value)
        $null = $shell.AddScript({
            function Get-FixtureAdminStatus { throw 'Calcul automatique inattendu' }
            . $fixtureProfile
            Get-Variable -Name PowerShellProfileVersion
            Remove-Alias -Name Get-ShellAdminStatus
            if ($IsWindows) { Get-ShellAdminStatus }
        })
        $result = @($shell.Invoke())
        $shell.Streams.Information | Should -BeNullOrEmpty
        $shell.Streams.Warning | Should -BeNullOrEmpty
        $shell.Streams.Error | Should -BeNullOrEmpty
        $result[0].Value | Should -Match '^\d+\.\d+\.\d+$'
        $result[0].Options | Should -Be 'ReadOnly'
        if ($IsWindows) {
            $result[1].AccountAdmin | Should -BeOfType ([bool])
            $result[1].IsShellElevated | Should -BeOfType ([bool])
        }
    }

    It 'conserve la bannière avec un marqueur TMUX générique' {
        $env:TMUX = '/tmp/tmux-1000/default,123,0'
        $null = $shell.AddScript({ . $fixtureProfile }).Invoke()
        $shell.Streams.Information[0].MessageData | Should -Match '^Microsoft\.PowerShell_profile\.ps1 v'
        $shell.Streams.Error | Should -BeNullOrEmpty
    }

    It 'indique les dépendances absentes et la durée en mode debug dans psmux' {
        $env:PSMUX_ACTIVE = '1'
        $env:POWERSHELL_PROFILE_DEBUG = '1'
        $null = $shell.AddScript({ . $fixtureProfile }).Invoke()
        $messages = @($shell.Streams.Information | ForEach-Object MessageData)
        $messages -join ' ' | Should -Match 'Update-ZoxidePrerequisite'
        $messages -join ' ' | Should -Match 'Update-FzfPrerequisite'
        $messages[-1] | Should -Match '^Profil PowerShell chargé en .+ ms\.$'
        $shell.Streams.Error | Should -BeNullOrEmpty
    }

    It 'ajoute la durée à la bannière uniquement en mode debug' {
        $env:POWERSHELL_PROFILE_DEBUG = '1'
        $null = $shell.AddScript({ . $fixtureProfile }).Invoke()
        $shell.Streams.Error | Should -BeNullOrEmpty
        $messages = @($shell.Streams.Information | ForEach-Object MessageData)
        $messages[-1] | Should -Match '^Profil PowerShell chargé en .+ ms\.$'
    }

    It 'transmet les chemins du profil local au script compagnon' {
        Set-Content -LiteralPath $script:FixtureLocalProfile -Value '$PsmuxWorkspace = @{ MainToolsPath = ''C:\Example\Tools'' }'
        Set-Content -LiteralPath $script:FixtureCompanion -Value 'param([hashtable] $Workspace) $Workspace.MainToolsPath'
        $null = $shell.AddScript({ . $fixtureProfile })
        @($shell.Invoke()) | Should -Be @('C:\Example\Tools')
        $shell.Streams.Error | Should -BeNullOrEmpty
    }

    It 'laisse la console disponible lorsque le rattachement échoue' {
        Set-Content -LiteralPath $script:FixtureLocalProfile -Value '$PsmuxWorkspace = @{ MainToolsPath = ''C:\Example\Tools'' }'
        Set-Content -LiteralPath $script:FixtureCompanion -Value 'throw ''rattachement impossible'''
        $null = $shell.AddScript({ . $fixtureProfile; 'console disponible' })
        @($shell.Invoke()) | Should -Be @('console disponible')
        $shell.Streams.Warning | Should -HaveCount 1
        $shell.Streams.Warning[0].Message | Should -Match 'rattachement impossible'
        $shell.Streams.Error | Should -BeNullOrEmpty
    }

    It 'nomme <Missing> absent et rend le prompt après le chargement' -ForEach @(
        @{ Missing = 'psmux'; Diagnostic = '(?i)psmux.+PATH' }
        @{ Missing = 'Initialize-PsmuxWorkspace.ps1'; Diagnostic = 'Initialize-PsmuxWorkspace\.ps1' }
    ) {
        Set-Content -LiteralPath $script:FixtureLocalProfile -Value '$PsmuxWorkspace = @{ MainToolsPath = ''test'' }'
        $shell.Runspace.SessionStateProxy.SetVariable('missingPsmux', ($Missing -eq 'psmux'))
        if ($Missing -eq 'psmux') {
            $companion = Join-Path (Split-Path -Parent $PSScriptRoot) 'tools/Initialize-PsmuxWorkspace.ps1'
            Copy-Item -LiteralPath $companion -Destination $script:FixtureCompanion
            $null = $shell.AddScript({ Set-Alias -Name Test-PsmuxInitInteractiveSession -Value Test-FixtureInteractive })
            $null = $shell.Invoke()
            $shell.Commands.Clear()
        }
        else { Remove-Item -LiteralPath $script:FixtureCompanion }
        $null = $shell.AddScript({ . $fixtureProfile; prompt })
        @($shell.Invoke()) | Should -Not -BeNullOrEmpty
        $shell.Streams.Warning | Should -HaveCount 1
        $shell.Streams.Warning[0].Message | Should -Match $Diagnostic
        if ($Missing -eq 'psmux') { $shell.Runspace.SessionStateProxy.GetVariable('muxQueries').Count | Should -Be 1 }
        $shell.Streams.Error | Should -BeNullOrEmpty
    }

    It 'appelle le compagnon une fois au démarrage puis une fois sur demande sans configuration locale' {
        Set-Content -LiteralPath $script:FixtureCompanion -Value 'param([hashtable] $Workspace) $Workspace.Count'
        $null = $shell.AddScript({ . $fixtureProfile; Start-PsmuxWorkspace })
        @($shell.Invoke()) | Should -Be @(0, 0)
        $shell.Runspace.SessionStateProxy.GetVariable('muxQueries').Count | Should -Be 0
        $shell.Streams.Warning | Should -BeNullOrEmpty
        $shell.Streams.Error | Should -BeNullOrEmpty
    }

    It 'signale la fonction absente et laisse la console disponible' {
        Set-Content -LiteralPath $script:FixtureLocalProfile -Value 'Remove-Item -LiteralPath Function:\Start-PsmuxWorkspace'
        $null = $shell.AddScript({ . $fixtureProfile; 'console disponible' })
        @($shell.Invoke()) | Should -Be @('console disponible')
        $shell.Streams.Error | Should -HaveCount 1
        $shell.Streams.Error[0].Exception.Message | Should -Match 'fonction Start-PsmuxWorkspace'
    }

    It 'signale le compagnon illisible et laisse la console disponible' -Skip:(-not $IsWindows) {
        $locked = [IO.File]::Open($script:FixtureCompanion, 'Open', 'Read', 'None')
        try {
            $null = $shell.AddScript({ . $fixtureProfile; 'console disponible' })
            @($shell.Invoke()) | Should -Be @('console disponible')
        }
        finally { $locked.Dispose() }
        $shell.Streams.Warning | Should -HaveCount 1
        $shell.Streams.Warning[0].Message | Should -Match 'Initialize-PsmuxWorkspace\.ps1'
        $shell.Streams.Error | Should -BeNullOrEmpty
    }

    It 'évite le démarrage automatique et manuel dans une session psmux (<Marker>)' -ForEach @(
        @{ Marker = 'TMUX' }; @{ Marker = 'PSMUX_ACTIVE' }; @{ Marker = 'PSMUX_SESSION' }
    ) {
        [Environment]::SetEnvironmentVariable($Marker, '1')
        Set-Content -LiteralPath $script:FixtureCompanion -Value 'throw ''démarrage inattendu'''
        $null = $shell.AddScript({ . $fixtureProfile; Start-PsmuxWorkspace })
        $shell.Invoke() | Should -BeNullOrEmpty
        $shell.Streams.Warning | Should -BeNullOrEmpty
        $shell.Streams.Error | Should -BeNullOrEmpty
    }

    It 'tolère les modules absents' {
        $null = $shell.AddScript({ . $fixtureProfile; $moduleQueries })
        $queries = @($shell.Invoke())
        $queries | Should -Contain 'PSReadLine/True'
        $queries | Should -Contain 'posh-git/False'
        $queries | Should -Not -Contain 'posh-git/True'
        $queries | Should -Not -Contain 'ZLocation/True'
        $queries | Should -Not -Contain 'Terminal-Icons/True'
        $shell.Streams.Warning | Should -BeNullOrEmpty
        $shell.Streams.Error | Should -BeNullOrEmpty
    }

    It 'importe PSReadLine dans la portée appelante et configure les flèches d''historique' {
        $moduleDirectory = Join-Path $caseDirectory 'PSReadLine'
        $null = New-Item -ItemType Directory -Path $moduleDirectory
        Set-Content -LiteralPath (Join-Path $moduleDirectory 'PSReadLine.psm1') -Value @'
function Set-PSReadLineOption { param($EditMode, $HistoryNoDuplicates, $HistorySearchCursorMovesToEnd, $BellStyle) }
function Set-PSReadLineKeyHandler { param($Key, $Function) "$Key/$Function" }
function Get-FixtureReadLine { 'chargé' }
'@
        $null = $shell.AddScript({ . $fixtureProfile; Get-FixtureReadLine })
        @($shell.Invoke()) | Should -Be @('UpArrow/HistorySearchBackward', 'DownArrow/HistorySearchForward', 'chargé')
        $shell.Streams.Warning | Should -BeNullOrEmpty
        $shell.Streams.Error | Should -BeNullOrEmpty
    }

    It 'importe posh-git après son installation dans un répertoire versionné' {
        $null = $shell.AddScript({ . $fixtureProfile })
        $null = $shell.Invoke()
        $shell.Commands.Clear()
        $versionDirectory = Join-Path $caseDirectory 'posh-git/1.2.3'
        $null = New-Item -ItemType Directory -Path $versionDirectory -Force
        Set-Content -LiteralPath (Join-Path $versionDirectory 'posh-git.psm1') -Value "function Get-FixtureGitStatus { 'OK' }"
        New-ModuleManifest -Path (Join-Path $versionDirectory 'posh-git.psd1') -ModuleVersion '1.2.3' `
            -RootModule 'posh-git.psm1' -FunctionsToExport 'Get-FixtureGitStatus'
        $null = $shell.AddScript({ . Import-PowerShellProfile -Path $fixtureProfile; Get-FixtureGitStatus })
        @($shell.Invoke()) | Should -Be @('OK')
        $shell.Streams.Warning | Should -BeNullOrEmpty
        $shell.Streams.Error | Should -BeNullOrEmpty
    }

    It 'importe posh-git dans la portée appelante et évite un second import' {
        $moduleDirectory = Join-Path $caseDirectory 'posh-git'
        $null = New-Item -ItemType Directory -Path $moduleDirectory
        Set-Content -LiteralPath (Join-Path $moduleDirectory 'posh-git.psm1') -Value "function Get-FixtureGitStatus { 'chargé' }"
        $null = $shell.AddScript({
            . $fixtureProfile
            Get-FixtureGitStatus
            $moduleQueries.Clear()
            . Import-PowerShellProfile -Path $fixtureProfile
            Get-FixtureGitStatus
            $moduleQueries | Where-Object { $_ -like 'posh-git/*' }
        })
        @($shell.Invoke()) | Should -Be @('chargé', 'chargé', 'posh-git/False')
        $shell.Streams.Warning | Should -BeNullOrEmpty
        $shell.Streams.Error | Should -BeNullOrEmpty
    }
}

Describe 'Statut administrateur du shell' -Tag 'PrePush' -Skip:(-not $IsWindows) {
    It 'renvoie deux booléens et peut être invoqué plusieurs fois' {
        $firstStatus = Get-ShellAdminStatus -ErrorAction Stop
        $secondStatus = Get-ShellAdminStatus -ErrorAction Stop

        $firstStatus.AccountAdmin | Should -BeOfType ([bool])
        $firstStatus.IsShellElevated | Should -BeOfType ([bool])
        $secondStatus.AccountAdmin | Should -Be $firstStatus.AccountAdmin
        $secondStatus.IsShellElevated | Should -Be $firstStatus.IsShellElevated
    }
}
