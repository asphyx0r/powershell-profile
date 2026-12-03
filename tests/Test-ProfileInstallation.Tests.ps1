BeforeAll {
    $script:RepoRoot = Split-Path -Parent $PSScriptRoot
    $script:Installer = Join-Path $script:RepoRoot 'tools/Install-Profile.ps1'
    $script:PwshExecutable = (Get-Process -Id $PID).Path
    $script:InstallHarness = Join-Path $TestDrive 'Invoke-IsolatedInstall.ps1'
    @'
param([string] $Installer, [string] $Destination, [string] $WorkingDirectory)
$ErrorActionPreference = 'Stop'
$PROFILE = [pscustomobject]@{
    CurrentUserCurrentHost = Join-Path $Destination 'Microsoft.PowerShell_profile.ps1'
    CurrentUserAllHosts = Join-Path $Destination 'profile.ps1'
}
$confirmationFile = Join-Path $WorkingDirectory 'confirmation.txt'
if (Test-Path -LiteralPath $confirmationFile -PathType Leaf) {
    function Read-Host([string] $Prompt) {
        if ($Prompt -like 'Continue with elevated privileges?*') { return 'Y' }
        [Console]::Out.WriteLine($Prompt)
        Get-Content -LiteralPath $confirmationFile -Raw
    }
}
Set-Location -LiteralPath $WorkingDirectory
& $Installer @args
exit $LASTEXITCODE
'@ | Set-Content -LiteralPath $script:InstallHarness -Encoding utf8
}

Describe 'Déploiement isolé du profil' {
    BeforeEach {
        $caseDirectory = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $caseDirectory
        $script:Destination = Join-Path $caseDirectory 'destination'
    }

    It 'trouve les fichiers du projet hors du dépôt et ne crée rien en simulation' {
        $result = & $script:PwshExecutable -NoProfile -NonInteractive -File $script:InstallHarness `
            $script:Installer $script:Destination $caseDirectory --dry-run 2>&1

        $LASTEXITCODE | Should -Be 0 -Because ($result -join [Environment]::NewLine)
        $plan = $result -join [Environment]::NewLine
        $plan | Should -Match ([regex]::Escape((Join-Path $script:RepoRoot 'Microsoft.PowerShell_profile.ps1')))
        $plan | Should -Match ([regex]::Escape((Join-Path $script:RepoRoot 'tools/Initialize-PsmuxWorkspace.ps1')))
        $script:Destination | Should -Not -Exist
        @(Get-ChildItem -LiteralPath $caseDirectory -Force).Count | Should -Be 0
    }

    It 'installe les deux scripts du projet dans la destination prévue' {
        $result = & $script:PwshExecutable -NoProfile -NonInteractive -File $script:InstallHarness `
            $script:Installer $script:Destination $caseDirectory --target Current --force 2>&1

        $LASTEXITCODE | Should -Be 0 -Because ($result -join [Environment]::NewLine)
        $profileHash = (Get-FileHash -LiteralPath (Join-Path $script:RepoRoot 'Microsoft.PowerShell_profile.ps1')).Hash
        $companionHash = (Get-FileHash -LiteralPath (Join-Path $script:RepoRoot 'tools/Initialize-PsmuxWorkspace.ps1')).Hash
        (Get-FileHash -LiteralPath (Join-Path $script:Destination 'Microsoft.PowerShell_profile.ps1')).Hash |
            Should -Be $profileHash
        (Get-FileHash -LiteralPath (Join-Path $script:Destination 'Psmux-Init.ps1')).Hash | Should -Be $companionHash
        @(Get-ChildItem -LiteralPath $script:Destination -Force -Name | Sort-Object) |
            Should -BeExactly @('Microsoft.PowerShell_profile.ps1', 'Psmux-Init.ps1')
    }

    It 'installe un profil personnalisé avec ou sans compagnon (<HasCompanion>)' -ForEach @(
        @{ HasCompanion = $true }
        @{ HasCompanion = $false }
    ) {
        $customProfile = Join-Path $caseDirectory 'custom.ps1'
        $customCompanion = Join-Path $caseDirectory 'psmux-init.ps1'
        Set-Content -LiteralPath $customProfile -Value '# Profil personnalisé'
        if ($HasCompanion) {
            Set-Content -LiteralPath $customCompanion -Value '# Compagnon personnalisé'
        }
        $result = & $script:PwshExecutable -NoProfile -NonInteractive -File $script:InstallHarness `
            $script:Installer $script:Destination $caseDirectory --profile custom.ps1 --target All --force 2>&1

        $LASTEXITCODE | Should -Be 0 -Because ($result -join [Environment]::NewLine)
        (Get-FileHash -LiteralPath (Join-Path $script:Destination 'profile.ps1')).Hash |
            Should -Be (Get-FileHash -LiteralPath $customProfile).Hash
        $targetCompanion = Join-Path $script:Destination 'psmux-init.ps1'
        if ($HasCompanion) {
            (Get-FileHash -LiteralPath $targetCompanion).Hash | Should -Be (Get-FileHash -LiteralPath $customCompanion).Hash
        }
        else {
            $targetCompanion | Should -Not -Exist
        }
    }

    It 'refuse le profil du projet quand le compagnon source est absent' {
        $incompletePackage = Join-Path $caseDirectory 'package'
        $packageTools = Join-Path $incompletePackage 'tools'
        $null = New-Item -ItemType Directory -Path $packageTools
        $incompleteInstaller = Join-Path $packageTools 'Install-Profile.ps1'
        Copy-Item -LiteralPath $script:Installer -Destination $incompleteInstaller
        Set-Content -LiteralPath (Join-Path $incompletePackage 'Microsoft.PowerShell_profile.ps1') -Value '# Profil'
        $result = & $script:PwshExecutable -NoProfile -NonInteractive -File $script:InstallHarness `
            $incompleteInstaller $script:Destination $caseDirectory --target Current --force 2>&1

        $LASTEXITCODE | Should -Be 1 -Because ($result -join [Environment]::NewLine)
        ($result -join [Environment]::NewLine) | Should -Match 'Required companion file does not exist'
        $script:Destination | Should -Not -Exist
    }

    It 'protège le profil existant lorsque le chemin du compagnon est un répertoire' {
        $companionDirectory = Join-Path $script:Destination 'Psmux-Init.ps1'
        $null = New-Item -ItemType Directory -Path $companionDirectory
        $existingProfile = Join-Path $script:Destination 'Microsoft.PowerShell_profile.ps1'
        Set-Content -LiteralPath $existingProfile -Value '# Profil existant'
        $result = & $script:PwshExecutable -NoProfile -NonInteractive -File $script:InstallHarness `
            $script:Installer $script:Destination $caseDirectory --target Current --force 2>&1

        $LASTEXITCODE | Should -Be 1 -Because ($result -join [Environment]::NewLine)
        ($result -join [Environment]::NewLine) | Should -Match 'Target companion path is occupied by a directory'
        Get-Content -LiteralPath $existingProfile | Should -BeExactly '# Profil existant'
        @(Get-ChildItem -LiteralPath $script:Destination -Force).Count | Should -Be 2
    }

    It 'exige exactement Y pour remplacer un compagnon seul (réponse <Response>)' -ForEach @(
        @{ Response = 'y'; ExitCode = 3 }
        @{ Response = 'Y'; ExitCode = 0 }
    ) {
        $null = New-Item -ItemType Directory -Path $script:Destination
        $existingCompanion = Join-Path $script:Destination 'Psmux-Init.ps1'
        Set-Content -LiteralPath $existingCompanion -Value '# Compagnon existant'
        Set-Content -LiteralPath (Join-Path $caseDirectory 'confirmation.txt') -Value $Response -NoNewline
        $result = & $script:PwshExecutable -NoProfile -NonInteractive -File $script:InstallHarness `
            $script:Installer $script:Destination $caseDirectory --target Current 2>&1

        $LASTEXITCODE | Should -Be $ExitCode -Because ($result -join [Environment]::NewLine)
        ($result -join [Environment]::NewLine) | Should -Match 'overwrite the existing companion'
        $targetProfile = Join-Path $script:Destination 'Microsoft.PowerShell_profile.ps1'
        if ($ExitCode -eq 3) {
            $targetProfile | Should -Not -Exist
            Get-Content -LiteralPath $existingCompanion | Should -BeExactly '# Compagnon existant'
            @(Get-ChildItem -LiteralPath $script:Destination -Force).Count | Should -Be 1
        }
        else {
            $targetProfile | Should -Exist
            $backup = Get-ChildItem -LiteralPath $script:Destination -Filter 'Psmux-Init.ps1.bak-*'
            Get-Content -LiteralPath $backup.FullName | Should -BeExactly '# Compagnon existant'
        }
    }

    It 'annule la modification du compagnon si le profil est verrouillé (<HasPreviousCompanion>)' -ForEach @(
        @{ HasPreviousCompanion = $true; FileCount = 2 }
        @{ HasPreviousCompanion = $false; FileCount = 1 }
    ) {
        $null = New-Item -ItemType Directory -Path $script:Destination
        $existingProfile = Join-Path $script:Destination 'Microsoft.PowerShell_profile.ps1'
        $existingCompanion = Join-Path $script:Destination 'Psmux-Init.ps1'
        Set-Content -LiteralPath $existingProfile -Value '# Profil existant'
        if ($HasPreviousCompanion) {
            Set-Content -LiteralPath $existingCompanion -Value '# Compagnon existant'
        }
        $profileLock = [IO.File]::Open($existingProfile, 'Open', 'Read', 'Read')
        try {
            $result = & $script:PwshExecutable -NoProfile -NonInteractive -File $script:InstallHarness `
                $script:Installer $script:Destination $caseDirectory --target Current --force --verbose 2>&1
            $LASTEXITCODE | Should -Be 1 -Because ($result -join [Environment]::NewLine)
        }
        finally {
            $profileLock.Dispose()
        }
        ($result -join [Environment]::NewLine) | Should -Match 'Rolling back companion file'
        Get-Content -LiteralPath $existingProfile | Should -BeExactly '# Profil existant'
        if ($HasPreviousCompanion) {
            Get-Content -LiteralPath $existingCompanion | Should -BeExactly '# Compagnon existant'
        }
        else {
            $existingCompanion | Should -Not -Exist
        }
        @(Get-ChildItem -LiteralPath $script:Destination -Force).Count | Should -Be $FileCount
    }
}
