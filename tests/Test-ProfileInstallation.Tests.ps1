BeforeAll {
    function Invoke-CaseInstaller([string[]] $Options, [string] $InstallerPath = $script:Installer) {
        $output = & $script:PwshExecutable -NoProfile -NonInteractive -File $script:InstallHarness `
            $InstallerPath $script:Destination (Split-Path -Parent $script:Destination) @Options 2>&1
        [pscustomobject]@{ Code = $LASTEXITCODE; Text = $output -join [Environment]::NewLine }
    }
    function Get-InstallerFunction([string] $FunctionName) {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:Installer, [ref] $null, [ref] $null)
        $function = $ast.Find({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $FunctionName
        }, $true)
        $function | Should -Not -BeNullOrEmpty
        return $function
    }
    function Test-InstalledAdminStatus([string] $Path, [int] $ExpectedCompilations) {
        $probe = Join-Path -Path $PSScriptRoot -ChildPath 'Test-WindowsAdminContext.ps1'
        $output = & $script:PwshExecutable -NoProfile -NonInteractive -File $probe -InstalledProfile $Path 2>&1
        $LASTEXITCODE | Should -Be 0 -Because ($output -join [Environment]::NewLine)
        $observed = ($output -join [Environment]::NewLine) | ConvertFrom-Json
        $observed.Success | Should -BeTrue
        $observed.Compilations | Should -Be $ExpectedCompilations
    }
    function Initialize-InstallInterleaving([string] $FunctionName, [scriptblock] $Action) {
        $function = Get-InstallerFunction -FunctionName $FunctionName
        $entryLine = $function.Body.EndBlock.Statements[0].Extent.StartLineNumber
        $setup = Join-Path (Split-Path -Parent $script:Destination) 'interleaving.ps1'
        @"
`$null = Set-PSBreakpoint -Script `$Installer -Line $entryLine -Action {
$Action
}
"@ | Add-Content -LiteralPath $setup
    }
    function Invoke-CaseInstallerProcess([string] $WorkingDirectory, [string] $Scope, [string] $Destination) {
        $start = [Diagnostics.ProcessStartInfo]::new($script:PwshExecutable)
        $start.UseShellExecute = $false
        $start.CreateNoWindow = $true
        $start.RedirectStandardInput = $true
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        foreach ($argument in @(
                '-NoProfile', '-NonInteractive', '-File', $script:InstallHarness, $script:Installer,
                $Destination, $WorkingDirectory, '--target', $Scope, '--profile', 'custom.ps1',
                '--force'
            )) {
            $start.ArgumentList.Add($argument)
        }
        $process = [Diagnostics.Process]::Start($start)
        $null = $process.StandardOutput.ReadToEndAsync()
        return $process
    }
    function Wait-InstallerDiagnostic([Diagnostics.Process] $Process, [string] $Message) {
        do {
            $read = $Process.StandardError.ReadLineAsync()
            if (-not $read.Wait(120000)) { throw "Timed out waiting for '$Message'." }
            $line = $read.Result
            if ($null -eq $line) { return $false }
        } until ($line.Contains($Message))
        return $true
    }
    function Wait-MarkedFixture([string[]] $Paths) {
        $wait = [Diagnostics.Stopwatch]::StartNew()
        do {
            try {
                foreach ($path in $Paths) { $null = [IO.File]::ReadAllBytes($path) }
                return
            }
            catch [System.UnauthorizedAccessException] {
                $denial = $_
                if ($wait.Elapsed.TotalSeconds -ge 30) {
                    Write-Verbose -Message $denial.Exception.Message
                    return
                }
                Start-Sleep -Milliseconds 500
            }
        } while ($true)
    }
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
$interleaving = Join-Path $WorkingDirectory 'interleaving.ps1'
if (Test-Path -LiteralPath $interleaving) { . $interleaving }
& $Installer @args
exit $LASTEXITCODE
'@ | Set-Content -LiteralPath $script:InstallHarness -Encoding utf8
}

Describe 'Déploiement isolé du profil' {
    BeforeEach {
        $caseDirectory = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $caseDirectory
        $script:Destination = Join-Path $caseDirectory 'destination'
        $script:DirectoryJunction = $null
    }
    AfterEach {
        if ($script:DirectoryJunction) {
            $script:DirectoryJunction.Delete()
            $script:DirectoryJunction.FullName | Should -Not -Exist
        }
    }

    It 'rejette <InvalidFile> ligne 2 avant toute écriture (simulation <DryRun>)' -ForEach @(
        @{ InvalidFile = 'custom.ps1'; DryRun = $false; Scope = 'Current'; Existing = $true }
        @{ InvalidFile = 'custom.ps1'; DryRun = $true;  Scope = 'All';     Existing = $false }
        @{ InvalidFile = 'psmux-init.ps1'; DryRun = $false; Scope = 'All'; Existing = $false }
        @{ InvalidFile = 'psmux-init.ps1'; DryRun = $true; Scope = 'Current'; Existing = $true }
        @{ InvalidFile = 'Microsoft.PowerShell_profile.local.ps1'; DryRun = $false; Scope = 'All'; Existing = $true }
    ) {
        $invalid = Join-Path $caseDirectory $InvalidFile
        foreach ($name in 'custom.ps1', 'psmux-init.ps1', 'Microsoft.PowerShell_profile.local.ps1') {
            $content = if ($name -eq $InvalidFile) { '# début', 'function Broken {' } else { '# valide' }
            Set-Content -LiteralPath (Join-Path $caseDirectory $name) -Value $content
        }
        if ($Existing) {
            $null = New-Item -ItemType Directory -Path $script:Destination
            foreach ($name in 'Microsoft.PowerShell_profile.ps1', 'Psmux-Init.ps1') {
                Set-Content -LiteralPath (Join-Path $script:Destination $name) -Value '# précédent'
            }
        }
        $options = @('--profile', 'custom.ps1', '--target', $Scope, '--force')
        if ($DryRun) { $options += '--dry-run' }
        $result = Invoke-CaseInstaller $options
        $result.Code | Should -Be 1
        $result.Text | Should -Match ([regex]::Escape($invalid) + ':2\b')
        if ($Existing) {
            $files = @(Get-ChildItem -LiteralPath $script:Destination -Force)
            $files.Count | Should -Be 2
            foreach ($file in $files) { Get-Content -LiteralPath $file.FullName | Should -BeExactly '# précédent' }
        }
        else { $script:Destination | Should -Not -Exist }
    }

    It 'libère le jeton Windows après le contrôle de rôle (échec <Fail>)' -Skip:(-not $IsWindows) -ForEach @(
        @{ Fail = $false }
        @{ Fail = $true }
    ) {
        $probe = @{}
        function Test-WindowsAdministrator([System.Security.Principal.WindowsIdentity] $Identity) {
            $probe.Token = $Identity.AccessToken
            $probe.OpenDuringCheck = -not $probe.Token.IsClosed
            if ($Fail) { throw 'Role check failed.' }
            return $true
        }
        $body = (Get-InstallerFunction -FunctionName 'Get-PrivilegeContext').Body.GetScriptBlock()
        if ($Fail) { { & $body } | Should -Throw '*Role check failed*' }
        else { (& $body).IsPrivileged | Should -BeTrue }
        $probe.OpenDuringCheck | Should -BeTrue
        $probe.Token.IsClosed | Should -BeTrue
    }

    It 'valide les sources sans les exécuter' {
        foreach ($name in 'custom.ps1', 'psmux-init.ps1', 'Microsoft.PowerShell_profile.local.ps1') {
            Set-Content -LiteralPath (Join-Path $caseDirectory $name) -Value "Set-Content -LiteralPath executed.txt -Value '$name'"
        }
        (Invoke-CaseInstaller @('--profile', 'custom.ps1', '--force')).Code | Should -Be 0
        (Join-Path $caseDirectory 'executed.txt') | Should -Not -Exist
    }

    It 'sérialise deux installations (<SecondScope>, jonction <ViaJunction>, cible existante <Existing>)' -ForEach @(
        @{ SecondScope = 'Current'; ViaJunction = $false; Existing = $true }
        @{ SecondScope = 'All'; ViaJunction = $false; Existing = $true }
        if ($IsWindows) {
            @{ SecondScope = 'Current'; ViaJunction = $true; Existing = $true }
            @{ SecondScope = 'All'; ViaJunction = $true; Existing = $false }
        }
    ) {
        $secondDirectory = Join-Path $caseDirectory 'second'
        $null = New-Item -ItemType Directory -Path $secondDirectory
        $secondDestination = $script:Destination
        if ($ViaJunction) {
            $script:DirectoryJunction = New-Item -ItemType Junction -Path "$caseDirectory-junction" `
                -Target $caseDirectory -ErrorAction Stop
            $secondDestination = Join-Path $script:DirectoryJunction.FullName 'destination'
        }
        foreach ($name in 'custom.ps1', 'psmux-init.ps1') {
            Set-Content -LiteralPath (Join-Path $caseDirectory $name) -Value "# first $name"
            Set-Content -LiteralPath (Join-Path $secondDirectory $name) -Value "# second $name"
        }
        $current = Join-Path $script:Destination 'Microsoft.PowerShell_profile.ps1'
        if ($Existing) {
            $null = New-Item -ItemType Directory -Path $script:Destination
            Set-Content -LiteralPath $current -Value '# initial profile'
        }
        Initialize-InstallInterleaving 'Install-StagedProfileFile' {
            if ($Change.Description -ne 'profile') { return }
            [Console]::Error.WriteLine('Paused after companion installation.')
            $null = [Console]::ReadLine()
        }

        $first = Invoke-CaseInstallerProcess -WorkingDirectory $caseDirectory -Scope Current `
            -Destination $script:Destination
        $second = $null
        try {
            (Wait-InstallerDiagnostic $first 'Paused after companion installation.') | Should -BeTrue
            $second = Invoke-CaseInstallerProcess -WorkingDirectory $secondDirectory -Scope $SecondScope `
                -Destination $secondDestination
            $waited = Wait-InstallerDiagnostic $second 'Waiting for another installation'
            $first.StandardInput.WriteLine()
            foreach ($process in $first, $second) {
                $diagnostics = $process.StandardError.ReadToEndAsync()
                $process.WaitForExit(120000) | Should -BeTrue
                $process.ExitCode | Should -Be 0 -Because $diagnostics.Result
            }
            $installedProfilePath = if ($SecondScope -eq 'Current') { $current }
            else { Join-Path $script:Destination 'profile.ps1' }
            $companion = Join-Path $script:Destination 'psmux-init.ps1'
            (Get-FileHash -LiteralPath $installedProfilePath).Hash |
                Should -Be (Get-FileHash -LiteralPath (Join-Path $secondDirectory 'custom.ps1')).Hash
            (Get-FileHash -LiteralPath $companion).Hash |
                Should -Be (Get-FileHash -LiteralPath (Join-Path $secondDirectory 'psmux-init.ps1')).Hash
            if ($SecondScope -eq 'All') {
                (Get-FileHash -LiteralPath $current).Hash |
                    Should -Be (Get-FileHash -LiteralPath (Join-Path $caseDirectory 'custom.ps1')).Hash
            }
            $waited | Should -BeTrue
        }
        finally {
            foreach ($process in $first, $second) {
                if ($null -eq $process) { continue }
                if (-not $process.HasExited) { $process.Kill(); $process.WaitForExit() }
                $process.Dispose()
            }
        }
    }

    It 'signale la contention sans verbose et sort en erreur si le verrou reste occupé' {
        $secondDirectory = Join-Path $caseDirectory 'second'
        $null = New-Item -ItemType Directory -Path $secondDirectory
        foreach ($directory in $caseDirectory, $secondDirectory) {
            [IO.File]::WriteAllText((Join-Path $directory 'custom.ps1'), '# profil')
        }
        Initialize-InstallInterleaving 'Install-StagedProfileFile' {
            [Console]::Error.WriteLine('Installer holds the lock.')
            $null = [Console]::ReadLine()
        }
        $first = Invoke-CaseInstallerProcess -WorkingDirectory $caseDirectory -Scope Current -Destination $script:Destination
        $second = $null
        try {
            (Wait-InstallerDiagnostic $first 'Installer holds the lock.') | Should -BeTrue
            $second = Invoke-CaseInstallerProcess -WorkingDirectory $secondDirectory -Scope All -Destination $script:Destination
            (Wait-InstallerDiagnostic $second 'Waiting for another installation') | Should -BeTrue
            $diagnostics = $second.StandardError.ReadToEndAsync()
            $second.WaitForExit(60000) | Should -BeTrue
            $second.ExitCode | Should -Be 1
            $diagnostics.Result | Should -Match 'Timed out waiting'
            $script:Destination | Should -Not -Exist
            $first.StandardInput.WriteLine()
            $first.WaitForExit(60000) | Should -BeTrue
            $first.ExitCode | Should -Be 0
        }
        finally {
            foreach ($process in $first, $second) {
                if ($null -eq $process) { continue }
                if (-not $process.HasExited) { $process.Kill(); $process.WaitForExit() }
                $process.Dispose()
            }
        }
    }

    It 'protège le compagnon partagé (<FirstScope> puis <SecondScope>, identique <Identical>, jonction <ViaJunction>)' -ForEach @(
        @{ FirstScope = 'Current'; SecondScope = 'All'; Identical = $true; ViaJunction = $false }
        @{ FirstScope = 'All'; SecondScope = 'Current'; Identical = $true; ViaJunction = $false }
        @{ FirstScope = 'Current'; SecondScope = 'All'; Identical = $false; ViaJunction = $false }
        @{ FirstScope = 'All'; SecondScope = 'Current'; Identical = $false; ViaJunction = $false }
        if ($IsWindows) {
            @{ FirstScope = 'Current'; SecondScope = 'All'; Identical = $false; ViaJunction = $true }
        }
    ) {
        $source = Join-Path $caseDirectory 'custom.ps1'
        $sourceCompanion = Join-Path $caseDirectory 'psmux-init.ps1'
        Set-Content -LiteralPath $source -Value '# first profile'
        Set-Content -LiteralPath $sourceCompanion -Value '# first companion'
        $installed = Invoke-CaseInstaller @('--target', $FirstScope, '--profile', 'custom.ps1', '--force')
        $installed.Code | Should -Be 0 -Because $installed.Text
        if ($ViaJunction) {
            $script:DirectoryJunction = New-Item -ItemType Junction -Path "$caseDirectory-junction" `
                -Target $script:Destination -ErrorAction Stop
            '$PROFILE.CurrentUserAllHosts = Join-Path "$WorkingDirectory-junction" "profile.ps1"' |
                Set-Content -LiteralPath (Join-Path $caseDirectory 'interleaving.ps1')
        }
        $profiles = @{ Current = 'Microsoft.PowerShell_profile.ps1'; All = 'profile.ps1' }
        $first = Join-Path $script:Destination $profiles[$FirstScope]
        $second = Join-Path $script:Destination $profiles[$SecondScope]
        $companion = Join-Path $script:Destination 'psmux-init.ps1'
        $originalProfile = (Get-FileHash -LiteralPath $first).Hash
        $originalCompanion = (Get-FileHash -LiteralPath $companion).Hash
        $originalTime = [IO.File]::GetLastWriteTimeUtc($companion)
        Set-Content -LiteralPath $source -Value '# second profile'
        if (-not $Identical) { Set-Content -LiteralPath $sourceCompanion -Value '# second companion' }

        $options = @('--target', $SecondScope, '--profile', 'custom.ps1')
        $impact = '(?im)^WARNING:[^\r\n]*Psmux-Init\.ps1[^\r\n]*\bCurrent\b[^\r\n]*\bAll\b'
        $preview = Invoke-CaseInstaller ($options + '--dry-run')
        $preview.Code | Should -Be 0 -Because $preview.Text
        if ($Identical) {
            $preview.Text | Should -Not -Match $impact
        }
        else {
            $preview.Text | Should -Match $impact
            (Invoke-CaseInstaller $options).Code | Should -Be 3
        }
        $confirmation = Join-Path $caseDirectory 'confirmation.txt'
        Set-Content -LiteralPath $confirmation -Value 'n' -NoNewline
        if (-not $Identical) {
            $refused = Invoke-CaseInstaller $options
            $refused.Code | Should -Be 3
            $refused.Text | Should -Match $impact
            $refused.Text | Should -Match 'companion overwrite was not confirmed'
            if ($SecondScope -eq 'All') { $options += '--force' }
            else { Set-Content -LiteralPath $confirmation -Value 'Y' -NoNewline }
        }
        $second | Should -Not -Exist
        @(Get-ChildItem -LiteralPath $script:Destination -Force).Count | Should -Be 2
        (Get-FileHash -LiteralPath $first).Hash | Should -Be $originalProfile
        (Get-FileHash -LiteralPath $companion).Hash | Should -Be $originalCompanion
        [IO.File]::GetLastWriteTimeUtc($companion) | Should -Be $originalTime

        $result = Invoke-CaseInstaller $options
        $result.Code | Should -Be 0 -Because $result.Text
        (Get-FileHash -LiteralPath $first).Hash | Should -Be $originalProfile
        (Get-FileHash -LiteralPath $second).Hash | Should -Be (Get-FileHash -LiteralPath $source).Hash
        (Get-FileHash -LiteralPath $companion).Hash | Should -Be (Get-FileHash -LiteralPath $sourceCompanion).Hash
        $backups = @(Get-ChildItem -LiteralPath $script:Destination -Filter 'psmux-init.ps1.bak-*')
        if ($Identical) {
            $result.Text | Should -Not -Match $impact
            $backups.Count | Should -Be 0
            [IO.File]::GetLastWriteTimeUtc($companion) | Should -Be $originalTime
        }
        else {
            $result.Text | Should -Match $impact
            if ($options -contains '--force') { $result.Text | Should -Not -Match 'overwrite the existing companion' }
            else { $result.Text | Should -Match 'overwrite the existing companion' }
            $backups.Count | Should -Be 1
            (Get-FileHash -LiteralPath $backups[0].FullName).Hash | Should -Be $originalCompanion
        }
    }

    It 'conserve les octets et les marques NTFS des trois sources (<Scope>, force <Force>, simulation <DryRun>)' `
        -Skip:(-not $IsWindows) -ForEach @(
        @{ Scope = 'Current'; Force = $false; Custom = $false; DryRun = $false }
        @{ Scope = 'All';     Force = $true;  Custom = $true;  DryRun = $false }
        @{ Scope = 'Current'; Force = $true;  Custom = $true;  DryRun = $true }
    ) {
        $toolDir = Join-Path $caseDirectory 'tools'
        $null = New-Item -ItemType Directory -Path $toolDir, $script:Destination
        $installer = Join-Path $toolDir 'Install-Profile.ps1'
        Copy-Item -LiteralPath $script:Installer -Destination $installer
        $localName = 'Microsoft.PowerShell_profile.local.ps1'
        $sourceNames = if ($Custom) { 'custom.ps1', 'psmux-init.ps1' }
        else { 'Microsoft.PowerShell_profile.ps1', 'tools/Initialize-PsmuxWorkspace.ps1' }
        $sourceNames += $localName
        $targetProfile = if ($Scope -eq 'All') { 'profile.ps1' } else { 'Microsoft.PowerShell_profile.ps1' }
        $targetCompanion = if ($Custom) { 'Psmux-Init.ps1' } else { 'Initialize-PsmuxWorkspace.ps1' }
        $targetNames = @($targetProfile, $targetCompanion, $localName)
        $mark = [Text.Encoding]::UTF8.GetBytes("[ZoneTransfer]`r`nZoneId=3`r`n")
        $oldMark = [Text.Encoding]::UTF8.GetBytes("[ZoneTransfer]`nZoneId=4`n")
        for ($i = 0; $i -lt $sourceNames.Count; $i++) {
            $source = Join-Path $caseDirectory $sourceNames[$i]
            $target = Join-Path $script:Destination $targetNames[$i]
            [IO.File]::WriteAllText($source, "# source $i`r`n", [Text.UnicodeEncoding]::new())
            [IO.File]::WriteAllBytes("${source}:Zone.Identifier", $mark)
            [IO.File]::WriteAllText($target, "# ancien $i")
            [IO.File]::WriteAllBytes("${target}:OriginalMetadata", $oldMark)
        }
        $markedSources = @($sourceNames | ForEach-Object { Join-Path $caseDirectory $_ })
        Wait-MarkedFixture -Paths $markedSources
        Set-Content -LiteralPath (Join-Path $caseDirectory 'confirmation.txt') -Value 'Y' -NoNewline
        $options = @('--target', $Scope)
        if ($Custom) { $options += '--profile', 'custom.ps1' }
        if ($Force) { $options += '--force' }
        if ($DryRun) { $options += '--dry-run' }
        $result = Invoke-CaseInstaller $options $installer
        if ($result.Code -eq 1) {
            # Some endpoints deny even read access to a marked PS1. Confirm the OS denial independently.
            foreach ($fixture in $markedSources) {
                if ($result.Text.Contains("File is not readable: $fixture.")) {
                    try { $null = [IO.File]::ReadAllBytes($fixture) }
                    catch [System.UnauthorizedAccessException] {
                        $accessError = $_
                        @(Get-ChildItem -LiteralPath $script:Destination -Force).Count | Should -Be $targetNames.Count
                        foreach ($targetName in $targetNames) {
                            $target = Join-Path $script:Destination $targetName
                            [IO.File]::ReadAllBytes("${target}:OriginalMetadata") | Should -Be $oldMark
                        }
                        Set-ItResult -Skipped -Because $accessError.Exception.Message
                        return
                    }
                }
            }
        }
        $result.Code | Should -Be 0 -Because $result.Text
        $result.Text | Should -Not -Match '(?i)unblock'
        for ($i = 0; $i -lt $sourceNames.Count; $i++) {
            $source = Join-Path $caseDirectory $sourceNames[$i]
            $target = Join-Path $script:Destination $targetNames[$i]
            [IO.File]::ReadAllBytes("${source}:Zone.Identifier") | Should -Be $mark
            if ($DryRun) {
                [IO.File]::ReadAllText($target) | Should -BeExactly "# ancien $i"
                [IO.File]::ReadAllBytes("${target}:OriginalMetadata") | Should -Be $oldMark
                @(Get-ChildItem -LiteralPath $script:Destination -Force).Count | Should -Be $targetNames.Count
            }
            else {
                [IO.File]::ReadAllBytes($target) | Should -Be ([IO.File]::ReadAllBytes($source))
                [IO.File]::ReadAllBytes("${target}:Zone.Identifier") | Should -Be $mark
                $backup = Get-ChildItem -LiteralPath $script:Destination -Filter "$($targetNames[$i]).bak-*"
                [IO.File]::ReadAllText($backup.FullName) | Should -BeExactly "# ancien $i"
                [IO.File]::ReadAllBytes("$($backup.FullName):OriginalMetadata") | Should -Be $oldMark
            }
        }
    }

    It 'copie les octets et Zone.Identifier sur des profils texte inertes (<Scope>, force <Force>)' `
        -Skip:(-not $IsWindows) -ForEach @(@{ Scope = 'Current'; Force = $false }, @{ Scope = 'All'; Force = $true }) {
        $null = New-Item -ItemType Directory -Path $script:Destination
        $source = Join-Path $caseDirectory 'fixture.txt'
        $target = Join-Path $script:Destination "$Scope.txt"
        $setup = Join-Path $caseDirectory 'interleaving.ps1'
        @'
$PROFILE.CurrentUserCurrentHost = Join-Path $Destination 'Current.txt'
$PROFILE.CurrentUserAllHosts = Join-Path $Destination 'All.txt'
'@ | Set-Content -LiteralPath $setup
        $mark = [Text.Encoding]::ASCII.GetBytes("[ZoneTransfer]`r`nZoneId=3`r`n")
        $oldMark = [Text.Encoding]::ASCII.GetBytes("[ZoneTransfer]`nZoneId=4`n")
        [IO.File]::WriteAllText($source, "# source`r`n", [Text.UnicodeEncoding]::new())
        [IO.File]::WriteAllBytes("${source}:Zone.Identifier", $mark)
        [IO.File]::WriteAllText($target, '# ancien')
        [IO.File]::WriteAllBytes("${target}:Zone.Identifier", $oldMark)
        Set-Content -LiteralPath (Join-Path $caseDirectory 'confirmation.txt') -Value 'Y' -NoNewline
        $options = @('--profile', 'fixture.txt', '--target', $Scope)
        if ($Force) { $options += '--force' }
        $result = Invoke-CaseInstaller $options
        $result.Code | Should -Be 0 -Because $result.Text
        $result.Text | Should -Not -Match '(?i)unblock'
        [IO.File]::ReadAllBytes($target) | Should -Be ([IO.File]::ReadAllBytes($source))
        [IO.File]::ReadAllBytes("${target}:Zone.Identifier") | Should -Be $mark
        [IO.File]::ReadAllBytes("${source}:Zone.Identifier") | Should -Be $mark
        $backup = Get-ChildItem -LiteralPath $script:Destination -Filter "$Scope.txt.bak-*"
        [IO.File]::ReadAllText($backup.FullName) | Should -BeExactly '# ancien'
        [IO.File]::ReadAllBytes("$($backup.FullName):Zone.Identifier") | Should -Be $oldMark
    }

    It 'refuse un flux Internet illisible avant toute modification' -Skip:(-not $IsWindows) {
        $source = Join-Path $caseDirectory 'fixture.txt'
        [IO.File]::WriteAllText($source, '# source')
        $streamPath = "${source}:Zone.Identifier"
        [IO.File]::WriteAllText($streamPath, "[ZoneTransfer]`r`nZoneId=3`r`n")
        $guard = [IO.File]::Open($streamPath, 'Open', 'Read', 'None')
        try {
            $result = Invoke-CaseInstaller @('--profile', 'fixture.txt', '--target', 'All', '--force')
            $result.Code | Should -Be 1
            $result.Text | Should -Match ([regex]::Escape($streamPath))
            $script:Destination | Should -Not -Exist
        }
        finally { $guard.Dispose() }
    }

    It 'sauvegarde le fichier effectivement remplacé, y compris sa modification de dernière minute' `
        -Skip:(-not $IsWindows) {
        $null = New-Item -ItemType Directory -Path $script:Destination
        $target = Join-Path $script:Destination 'profile.ps1'
        [IO.File]::WriteAllText($target, '# ancien')
        Set-Content -LiteralPath (Join-Path $caseDirectory 'custom.ps1') -Value '# nouveau'
        Initialize-InstallInterleaving 'Publish-StagedProfileFile' {
            [IO.File]::WriteAllText($Change.Path, '# édition concurrente')
            [IO.File]::WriteAllBytes("$($Change.Path):Note", [byte[]](9, 0, 7))
        }
        $result = Invoke-CaseInstaller @('--profile', 'custom.ps1', '--target', 'All', '--force')
        $result.Code | Should -Be 0 -Because $result.Text
        Get-Content -LiteralPath $target | Should -BeExactly '# nouveau'
        $backup = Get-ChildItem -LiteralPath $script:Destination -Filter 'profile.ps1.bak-*'
        [IO.File]::ReadAllText($backup.FullName) | Should -BeExactly '# édition concurrente'
        [IO.File]::ReadAllBytes("$($backup.FullName):Note") | Should -Be ([byte[]](9, 0, 7))
    }

    It 'préserve une cible apparue juste avant le renommage, même avec force' {
        Set-Content -LiteralPath (Join-Path $caseDirectory 'custom.ps1') -Value '# nouveau'
        Initialize-InstallInterleaving 'Publish-StagedProfileFile' {
            [IO.File]::WriteAllText($Change.Path, '# édition concurrente')
        }
        $result = Invoke-CaseInstaller @('--profile', 'custom.ps1', '--target', 'All', '--force')
        $result.Code | Should -Be 1 -Because $result.Text
        $target = Join-Path $script:Destination 'profile.ps1'
        [IO.File]::ReadAllText($target) | Should -BeExactly '# édition concurrente'
        @(Get-ChildItem -LiteralPath $script:Destination -Force).Count | Should -Be 1
    }

    It 'conserve la sauvegarde capturée si le nom annoncé a été pris entre-temps' {
        $null = New-Item -ItemType Directory -Path $script:Destination
        $target = Join-Path $script:Destination 'profile.ps1'
        [IO.File]::WriteAllText($target, '# original')
        [IO.File]::WriteAllText((Join-Path $caseDirectory 'custom.ps1'), '# nouveau')
        Initialize-InstallInterleaving 'Publish-StagedProfileFile' {
            [IO.File]::WriteAllText($BackupPath, '# fichier concurrent')
        }
        $result = Invoke-CaseInstaller @('--profile', 'custom.ps1', '--target', 'All', '--force')
        $result.Code | Should -Be 0 -Because $result.Text
        [IO.File]::ReadAllText($target) | Should -BeExactly '# nouveau'
        $backups = @(Get-ChildItem -LiteralPath $script:Destination -Filter 'profile.ps1.bak-*')
        $backups.Count | Should -Be 2
        @($backups | ForEach-Object { [IO.File]::ReadAllText($_.FullName) } | Sort-Object) |
            Should -BeExactly @('# fichier concurrent', '# original')
        $original = $backups | Where-Object { [IO.File]::ReadAllText($_.FullName) -ceq '# original' }
        $result.Text | Should -Match ('(?m)^Backup: ' + [regex]::Escape($original.FullName))
    }

    It 'restaure le compagnon depuis la sauvegarde effectivement retenue après une collision' -Skip:(-not $IsWindows) {
        $null = New-Item -ItemType Directory -Path $script:Destination
        $profilePath = Join-Path $script:Destination 'profile.ps1'
        $companion = Join-Path $script:Destination 'Initialize-PsmuxWorkspace.ps1'
        [IO.File]::WriteAllText($profilePath, '# profil')
        [IO.File]::WriteAllText($companion, '# compagnon précédent')
        Initialize-InstallInterleaving 'Publish-StagedProfileFile' {
            [IO.File]::WriteAllText($BackupPath, '# fichier concurrent')
        }
        $guard = [IO.File]::Open($profilePath, 'Open', 'Read', 'Read')
        try { $result = Invoke-CaseInstaller @('--target', 'All', '--force', '--verbose') }
        finally { $guard.Dispose() }
        $result.Code | Should -Be 1
        $result.Text | Should -Match 'Rolling back companion file'
        $result.Text | Should -Not -Match 'Rollback failed'
        [IO.File]::ReadAllText($profilePath) | Should -BeExactly '# profil'
        [IO.File]::ReadAllText($companion) | Should -BeExactly '# compagnon précédent'
        $backups = @(Get-ChildItem -LiteralPath $script:Destination -Filter 'Initialize-PsmuxWorkspace.ps1.bak-*')
        $backups.Count | Should -Be 1
        [IO.File]::ReadAllText($backups[0].FullName) | Should -BeExactly '# fichier concurrent'
    }

    It 'restaure la paire si la première lecture du profil publié échoue temporairement' -Skip:(-not $IsWindows) {
        $null = New-Item -ItemType Directory -Path $script:Destination
        $profilePath = Join-Path $script:Destination 'profile.ps1'
        $companion = Join-Path $script:Destination 'Initialize-PsmuxWorkspace.ps1'
        [IO.File]::WriteAllText($profilePath, '# ancien profil')
        [IO.File]::WriteAllBytes("${profilePath}:Note", [byte[]](9, 0, 7))
        [IO.File]::SetAttributes($profilePath, [IO.FileAttributes]::Hidden)
        [IO.File]::WriteAllText($companion, '# ancien compagnon')
        Initialize-InstallInterleaving 'Assert-ProfileFileState' {
            if ([IO.Path]::GetFileName($Path) -ceq 'profile.ps1') {
                $script:verificationGuard = [IO.File]::Open($Path, 'Open', 'Read', 'None')
            }
        }
        Initialize-InstallInterleaving 'Save-ProfileRecoveryFile' {
            if ($script:verificationGuard) { $script:verificationGuard.Dispose() }
        }
        $result = Invoke-CaseInstaller @('--target', 'All', '--force', '--verbose')
        $result.Code | Should -Be 1
        $result.Text | Should -Match 'Rolling back profile file'
        $result.Text | Should -Match 'Rolling back companion file'
        $result.Text | Should -Not -Match 'Manual recovery' -Because $result.Text
        [IO.File]::ReadAllText($profilePath) | Should -BeExactly '# ancien profil'
        [IO.File]::ReadAllBytes("${profilePath}:Note") | Should -Be ([byte[]](9, 0, 7))
        [bool]([IO.File]::GetAttributes($profilePath) -band [IO.FileAttributes]::Hidden) | Should -BeTrue
        [IO.File]::ReadAllText($companion) | Should -BeExactly '# ancien compagnon'
        @(Get-ChildItem -LiteralPath $script:Destination -Force).Count | Should -Be 2
    }

    It 'conserve la paire publiée et indique les deux sauvegardes réelles après édition de <Edit>' `
        -Skip:(-not $IsWindows) -ForEach @(@{ Edit = 'profil' }, @{ Edit = 'flux' }, @{ Edit = 'compagnon' }) {
        $null = New-Item -ItemType Directory -Path $script:Destination
        $profilePath = Join-Path $script:Destination 'profile.ps1'
        $companion = Join-Path $script:Destination 'Psmux-Init.ps1'
        foreach ($pair in @(@($profilePath, 'ancien profil'), @($companion, 'ancien compagnon'),
                @((Join-Path $caseDirectory 'custom.ps1'), 'nouveau profil'),
                @((Join-Path $caseDirectory 'psmux-init.ps1'), 'nouveau compagnon'))) {
            [IO.File]::WriteAllText($pair[0], "# $($pair[1])")
        }
        Initialize-InstallInterleaving 'Publish-StagedProfileFile' {
            [IO.File]::WriteAllText($BackupPath, '# collision')
        }
        $action = switch ($Edit) {
            'profil' { { if ($Path -like '*\profile.ps1') { [IO.File]::WriteAllText($Path, '# édition') } } }
            'flux' { { if ($Path -like '*\profile.ps1') { [IO.File]::WriteAllBytes("${Path}:Note", [byte[]](1, 0, 8)) } } }
            'compagnon' { {
                if ($Path -like '*\profile.ps1') {
                    [IO.File]::WriteAllText((Join-Path $Destination 'Psmux-Init.ps1'), '# édition compagnon')
                    [IO.File]::WriteAllText((Join-Path $WorkingDirectory 'custom.ps1'), '# source modifiée')
                }
            } }
        }
        Initialize-InstallInterleaving 'Assert-ProfileFileState' $action
        $result = Invoke-CaseInstaller @('--profile', 'custom.ps1', '--target', 'All', '--force')
        $result.Code | Should -Be 1
        $manual = ($result.Text -split [Environment]::NewLine | Where-Object { $_ -match 'Manual recovery' }) -join ' '
        foreach ($file in $profilePath, $companion) {
            $manual | Should -Match ([regex]::Escape($file))
            $backups = @(Get-ChildItem -LiteralPath $script:Destination -Filter "$([IO.Path]::GetFileName($file)).bak-*")
            $backups.Count | Should -Be 2
            $original = @($backups | Where-Object { [IO.File]::ReadAllText($_.FullName) -like '# ancien *' })
            $original.Count | Should -Be 1
            $manual | Should -Match ([regex]::Escape($original[0].FullName))
            $collision = @($backups | Where-Object { [IO.File]::ReadAllText($_.FullName) -ceq '# collision' })
            $collision.Count | Should -Be 1
            $manual | Should -Not -Match ([regex]::Escape($collision[0].FullName))
        }
        $expectedProfile = if ($Edit -eq 'profil') { '# édition' } else { '# nouveau profil' }
        $expectedCompanion = if ($Edit -eq 'compagnon') { '# édition compagnon' } else { '# nouveau compagnon' }
        [IO.File]::ReadAllText($profilePath) | Should -BeExactly $expectedProfile
        [IO.File]::ReadAllText($companion) | Should -BeExactly $expectedCompanion
        if ($Edit -eq 'flux') { [IO.File]::ReadAllBytes("${profilePath}:Note") | Should -Be ([byte[]](1, 0, 8)) }
        @(Get-ChildItem -LiteralPath $script:Destination -Force).Count | Should -Be 6
    }

    It 'nettoie le staging si la copie de la source échoue' {
        $null = New-Item -ItemType Directory -Path $script:Destination
        $source = Join-Path $caseDirectory 'custom.ps1'
        [IO.File]::WriteAllText($source, '# source')
        Initialize-InstallInterleaving 'Copy-ProfileToStage' {
            [IO.File]::WriteAllText($stagingPath, '# contenu partiel')
            [IO.File]::Move($SourcePath, "$SourcePath.moved")
        }
        $result = Invoke-CaseInstaller @('--profile', 'custom.ps1', '--target', 'All', '--force')
        $result.Code | Should -Be 1
        "$source.moved" | Should -Exist
        @(Get-ChildItem -LiteralPath $script:Destination -Force).Count | Should -Be 0
    }

    It 'préserve le compagnon modifié au début de la restauration et son original (<Edit>)' `
        -Skip:(-not $IsWindows) -ForEach @(@{ Edit = 'content' }, @{ Edit = 'stream' }) {
        $null = New-Item -ItemType Directory -Path $script:Destination
        $target = Join-Path $script:Destination 'profile.ps1'
        $companion = Join-Path $script:Destination 'Initialize-PsmuxWorkspace.ps1'
        [IO.File]::WriteAllText($target, '# profil')
        [IO.File]::WriteAllText($companion, '# compagnon précédent')
        $action = if ($Edit -eq 'content') { { [IO.File]::WriteAllText($Change.Path, '# édition concurrente') } }
        else { { [IO.File]::WriteAllBytes("$($Change.Path):Note", [byte[]](5, 0, 4)) } }
        Initialize-InstallInterleaving 'Save-ProfileRecoveryFile' $action
        $lock = [IO.File]::Open($target, 'Open', 'Read', 'Read')
        try { $result = Invoke-CaseInstaller @('--target', 'All', '--force') }
        finally { $lock.Dispose() }
        $result.Code | Should -Be 1
        $result.Text | Should -Match 'Rollback failed'
        $backup = Get-ChildItem -LiteralPath $script:Destination -Filter 'Initialize-PsmuxWorkspace.ps1.bak-*'
        [IO.File]::ReadAllText($backup.FullName) | Should -BeExactly '# compagnon précédent'
        $result.Text | Should -Match ([regex]::Escape($backup.FullName))
        if ($Edit -eq 'content') {
            [IO.File]::ReadAllText($companion) | Should -BeExactly '# édition concurrente'
        }
        else { [IO.File]::ReadAllBytes("${companion}:Note") | Should -Be ([byte[]](5, 0, 4)) }
    }

    It 'préserve une nouvelle cible entre le contrôle du compagnon capturé et la restauration' `
        -Skip:(-not $IsWindows) {
        $null = New-Item -ItemType Directory -Path $script:Destination
        $target = Join-Path $script:Destination 'profile.ps1'
        $companion = Join-Path $script:Destination 'Initialize-PsmuxWorkspace.ps1'
        [IO.File]::WriteAllText($target, '# profil')
        [IO.File]::WriteAllText($companion, '# compagnon précédent')
        Initialize-InstallInterleaving 'Restore-ProfileBackup' {
            [IO.File]::WriteAllText($Change.Path, '# édition concurrente')
        }
        $lock = [IO.File]::Open($target, 'Open', 'Read', 'Read')
        try { $result = Invoke-CaseInstaller @('--target', 'All', '--force') }
        finally { $lock.Dispose() }
        $result.Code | Should -Be 1
        [IO.File]::ReadAllText($companion) | Should -BeExactly '# édition concurrente'
        $backup = Get-ChildItem -LiteralPath $script:Destination -Filter 'Initialize-PsmuxWorkspace.ps1.bak-*'
        $captured = Get-ChildItem -LiteralPath $script:Destination -Filter 'Initialize-PsmuxWorkspace.ps1.recovery-*'
        [IO.File]::ReadAllText($backup.FullName) | Should -BeExactly '# compagnon précédent'
        (Get-FileHash -LiteralPath $captured.FullName).Hash |
            Should -Be (Get-FileHash -LiteralPath (Join-Path $script:RepoRoot 'tools/Initialize-PsmuxWorkspace.ps1')).Hash
        foreach ($path in $companion, $backup.FullName, $captured.FullName) {
            $result.Text | Should -Match ([regex]::Escape($path))
        }
    }

    It 'garde la capture si le nom du compagnon initialement absent est réoccupé pendant la restauration' `
        -Skip:(-not $IsWindows) {
        $null = New-Item -ItemType Directory -Path $script:Destination
        $profilePath = Join-Path $script:Destination 'profile.ps1'
        $companion = Join-Path $script:Destination 'Initialize-PsmuxWorkspace.ps1'
        [IO.File]::WriteAllText($profilePath, '# ancien profil')
        Initialize-InstallInterleaving 'Restore-ProfileBackup' {
            [IO.File]::WriteAllText($Change.Path, '# édition concurrente')
        }
        $guard = [IO.File]::Open($profilePath, 'Open', 'Read', 'Read')
        try { $result = Invoke-CaseInstaller @('--target', 'All', '--force') }
        finally { $guard.Dispose() }
        $result.Code | Should -Be 1
        $manual = ($result.Text -split [Environment]::NewLine | Where-Object { $_ -match 'Manual recovery' }) -join ' '
        $manual | Should -Match 'initially absent target was recreated'
        $manual | Should -Match 'Original backup: none created'
        $capture = @(Get-ChildItem -LiteralPath $script:Destination -Filter 'Initialize-PsmuxWorkspace.ps1.recovery-*')
        $capture.Count | Should -Be 1
        foreach ($path in $profilePath, $companion, $capture[0].FullName) {
            $manual | Should -Match ([regex]::Escape($path))
        }
        (Get-FileHash -LiteralPath $capture[0].FullName).Hash |
            Should -Be (Get-FileHash -LiteralPath (Join-Path $script:RepoRoot 'tools/Initialize-PsmuxWorkspace.ps1')).Hash
        [IO.File]::ReadAllText($companion) | Should -BeExactly '# édition concurrente'
        [IO.File]::ReadAllText($profilePath) | Should -BeExactly '# ancien profil'
    }

    It 'traite le compagnon indépendamment du profil déjà en place (existant <Existing>)' -ForEach @(
        @{ Existing = $false }
        @{ Existing = $true }
    ) {
        $toolDir = Join-Path $script:Destination 'tools'
        $null = New-Item -ItemType Directory -Path $toolDir -Force
        Copy-Item -LiteralPath $script:Installer -Destination $toolDir
        $installer = Join-Path $toolDir 'Install-Profile.ps1'
        $profileFile = Join-Path $script:Destination 'Microsoft.PowerShell_profile.ps1'
        $src = Join-Path $toolDir 'Initialize-PsmuxWorkspace.ps1'
        $dest = Join-Path $script:Destination 'Initialize-PsmuxWorkspace.ps1'
        Set-Content -LiteralPath $profileFile -Value '# profil en place'
        Set-Content -LiteralPath (Join-Path $script:Destination 'Microsoft.PowerShell_profile.local.ps1') -Value '# réglages en place'
        Set-Content -LiteralPath $src -Value '# nouveau compagnon'
        $before = Get-Item -LiteralPath $profileFile
        $modified = $before.LastWriteTimeUtc
        $attributes = $before.Attributes
        if ($Existing) { Set-Content -LiteralPath $dest -Value '# ancien compagnon' }
        $result = Invoke-CaseInstaller @('--target', 'Current', '--dry-run') $installer
        $result.Code | Should -Be 0
        $action = if ($Existing) { 'replace' } else { 'install' }
        $result.Text | Should -Match "Companion action:\s+$action"
        if ($Existing) {
            Set-Content -LiteralPath (Join-Path $caseDirectory 'confirmation.txt') -Value 'n' -NoNewline
            (Invoke-CaseInstaller @('--target', 'Current') $installer).Code | Should -Be 3
            Get-Content -LiteralPath $dest | Should -BeExactly '# ancien compagnon'
        }
        else { $dest | Should -Not -Exist }
        Set-Content -LiteralPath (Join-Path $caseDirectory 'confirmation.txt') -Value 'Y' -NoNewline
        $result = Invoke-CaseInstaller @('--target', 'Current') $installer
        $result.Code | Should -Be 0 -Because $result.Text
        $result.Text | Should -Not -Match 'overwrite the existing profile'
        Get-Content -LiteralPath $dest | Should -BeExactly '# nouveau compagnon'
        if ($Existing) {
            $backup = Get-ChildItem -LiteralPath $script:Destination -Filter 'Initialize-PsmuxWorkspace.ps1.bak-*'
            Get-Content -LiteralPath $backup.FullName | Should -BeExactly '# ancien compagnon'
        }
        @(Get-ChildItem -LiteralPath $script:Destination -Filter 'Microsoft.PowerShell_profile.ps1.bak-*').Count | Should -Be 0
        Get-Content -LiteralPath $profileFile | Should -BeExactly '# profil en place'
        (Get-Item -LiteralPath $profileFile).LastWriteTimeUtc | Should -Be $modified
        (Get-Item -LiteralPath $profileFile).Attributes | Should -Be $attributes
    }

    It 'installe deux versions depuis des sources protégées sans propager la lecture seule' -Skip:(-not $IsWindows) {
        $sources = @('custom.ps1', 'psmux-init.ps1')
        $targets = @('profile.ps1', 'Psmux-Init.ps1')
        foreach ($version in 1, 2) {
            foreach ($name in $sources) {
                $file = [IO.FileInfo]::new((Join-Path $caseDirectory $name))
                if ($file.Exists) { $file.IsReadOnly = $false }
                Set-Content -LiteralPath $file.FullName -Value "# $name version $version"
                $file.Refresh()
                $file.IsReadOnly = $true
            }
            $result = Invoke-CaseInstaller @('--target', 'All', '--profile', 'custom.ps1', '--force')
            $result.Code | Should -Be 0 -Because $result.Text
            for ($i = 0; $i -lt $sources.Count; $i++) {
                $target = Join-Path $script:Destination $targets[$i]
                (Get-Item -LiteralPath (Join-Path $caseDirectory $sources[$i])).IsReadOnly | Should -BeTrue
                (Get-Item -LiteralPath $target).IsReadOnly | Should -BeFalse
                Get-Content -LiteralPath $target | Should -BeExactly "# $($sources[$i]) version $version"
                if ($version -eq 2) {
                    $backup = Get-ChildItem -LiteralPath $script:Destination -Filter "$($targets[$i]).bak-*"
                    Get-Content -LiteralPath $backup.FullName | Should -BeExactly "# $($sources[$i]) version 1"
                }
            }
        }
    }

    It 'protège les anciennes cibles en lecture seule (accord <Answer>)' -Skip:(-not $IsWindows) -ForEach @(
        @{ Answer = 'n' }; @{ Answer = 'Y' }; @{ Answer = '--force' }
    ) {
        $null = New-Item -ItemType Directory -Path $script:Destination
        $names = @('profile.ps1', 'Initialize-PsmuxWorkspace.ps1')
        foreach ($name in $names) {
            $path = Join-Path $script:Destination $name
            Set-Content -LiteralPath $path -Value "# ancien $name"
            (Get-Item -LiteralPath $path).IsReadOnly = $true
        }
        $options = @('--target', 'All')
        if ($Answer -eq '--force') { $options += '--force' }
        else { Set-Content -LiteralPath (Join-Path $caseDirectory 'confirmation.txt') -Value $Answer -NoNewline }
        $result = Invoke-CaseInstaller $options
        foreach ($name in $names) {
            $path = Join-Path $script:Destination $name
            if ($Answer -ne '--force') {
                $result.Text | Should -Match ('(?im)^.*read-only[^\r\n]*' + [regex]::Escape($path))
            }
            if ($Answer -eq 'n') {
                $result.Code | Should -Be 3
                @(Get-ChildItem -LiteralPath $script:Destination -Force).Count | Should -Be 2
                foreach ($oldName in $names) {
                    $oldPath = Join-Path $script:Destination $oldName
                    (Get-Item -LiteralPath $oldPath).IsReadOnly | Should -BeTrue
                    Get-Content -LiteralPath $oldPath | Should -BeExactly "# ancien $oldName"
                }
                break
            }
            $result.Code | Should -Be 0 -Because $result.Text
            (Get-Item -LiteralPath $path).IsReadOnly | Should -BeFalse
            $backup = Get-ChildItem -LiteralPath $script:Destination -Filter "$name.bak-*"
            $backup.IsReadOnly | Should -BeTrue
            Get-Content -LiteralPath $backup.FullName | Should -BeExactly "# ancien $name"
        }
    }

    It 'restaure les deux fichiers protégés si Windows refuse le remplacement du profil' -Skip:(-not $IsWindows) {
        $null = New-Item -ItemType Directory -Path $script:Destination
        $paths = @('profile.ps1', 'Initialize-PsmuxWorkspace.ps1') | ForEach-Object { Join-Path $script:Destination $_ }
        $original = foreach ($path in $paths) {
            Set-Content -LiteralPath $path -Value "# $path"
            (Get-Item -LiteralPath $path).IsReadOnly = $true
            (Get-Item -LiteralPath $path).Attributes
        }
        # Ce partage autorise la lecture et l'écriture, mais bloque le renommage final.
        $lock = [IO.File]::Open($paths[0], 'Open', 'Read', 'ReadWrite')
        try {
            $result = Invoke-CaseInstaller @('--target', 'All', '--force', '--verbose')
            $result.Code | Should -Be 1
            $result.Text | Should -Match 'Rolling back companion file'
            $result.Text | Should -Not -Match 'Rollback failed' -Because $result.Text
        }
        finally { $lock.Dispose() }
        @(Get-ChildItem -LiteralPath $script:Destination -Force).Count | Should -Be 2
        for ($i = 0; $i -lt $paths.Count; $i++) {
            Get-Content -LiteralPath $paths[$i] | Should -BeExactly "# $($paths[$i])"
            (Get-Item -LiteralPath $paths[$i]).Attributes | Should -Be $original[$i]
        }
    }

    It 'trouve les fichiers du projet hors du dépôt et ne crée rien en simulation' {
        $result = & $script:PwshExecutable -NoProfile -NonInteractive -File $script:InstallHarness `
            $script:Installer $script:Destination $caseDirectory --dry-run 2>&1

        $LASTEXITCODE | Should -Be 0 -Because ($result -join [Environment]::NewLine)
        $plan = $result -join [Environment]::NewLine
        $plan | Should -Match ([regex]::Escape((Join-Path $script:RepoRoot 'Microsoft.PowerShell_profile.ps1')))
        $plan | Should -Match ([regex]::Escape((Join-Path $script:RepoRoot 'tools/Initialize-PsmuxWorkspace.ps1')))
        $plan | Should -Match ([regex]::Escape((Join-Path $script:RepoRoot 'Microsoft.PowerShell_profile.local.ps1')))
        if ($IsWindows) { $plan | Should -Match 'Microsoft.PowerShell_profile.ps1.admin.dll' }
        $script:Destination | Should -Not -Exist
        @(Get-ChildItem -LiteralPath $caseDirectory -Force).Count | Should -Be 0
    }

    It 'installe le profil, le compagnon et les réglages locaux du dépôt (<Scope>)' -ForEach @(
        @{ Scope = 'Current'; ProfileName = 'Microsoft.PowerShell_profile.ps1' }
        @{ Scope = 'All'; ProfileName = 'profile.ps1' }
    ) {
        $result = Invoke-CaseInstaller @('--target', $Scope, '--force')
        $result.Code | Should -Be 0 -Because $result.Text
        $profileHash = (Get-FileHash -LiteralPath (Join-Path $script:RepoRoot 'Microsoft.PowerShell_profile.ps1')).Hash
        $companionHash = (Get-FileHash -LiteralPath (Join-Path $script:RepoRoot 'tools/Initialize-PsmuxWorkspace.ps1')).Hash
        (Get-FileHash -LiteralPath (Join-Path $script:Destination $ProfileName)).Hash |
            Should -Be $profileHash
        (Get-FileHash -LiteralPath (Join-Path $script:Destination 'Initialize-PsmuxWorkspace.ps1')).Hash | Should -Be $companionHash
        $localName = 'Microsoft.PowerShell_profile.local.ps1'
        (Get-FileHash -LiteralPath (Join-Path $script:Destination $localName)).Hash |
            Should -Be (Get-FileHash -LiteralPath (Join-Path $script:RepoRoot $localName)).Hash
        $expectedCount = if ($IsWindows) { 5 } else { 3 }
        @(Get-ChildItem -LiteralPath $script:Destination -Force).Count | Should -Be $expectedCount
        if ($IsWindows) {
            $dll = Join-Path $script:Destination "$ProfileName.admin.dll"
            $dll | Should -Exist
            "$dll.sha256" | Should -Exist
            (Get-Content -LiteralPath "$dll.sha256" -Raw) | Should -Match (Get-FileHash -LiteralPath $dll).Hash
            Test-InstalledAdminStatus -Path (Join-Path $script:Destination $ProfileName) -ExpectedCompilations 0
        }
    }

    It 'recompile une fois en mémoire si la DLL est incompatible, altérée ou absente' -Skip:(-not $IsWindows) {
        $installed = Invoke-CaseInstaller @('--target', 'Current', '--force')
        $installed.Code | Should -Be 0 -Because $installed.Text
        $path = Join-Path $script:Destination 'Microsoft.PowerShell_profile.ps1'
        $dll = "$path.admin.dll"
        $checksum = [IO.File]::ReadAllText("$dll.sha256")
        [IO.File]::WriteAllText("$dll.sha256", ($checksum -replace '^\d+', '0'))
        Test-InstalledAdminStatus -Path $path -ExpectedCompilations 1
        [IO.File]::WriteAllText("$dll.sha256", $checksum)
        [IO.File]::WriteAllText($dll, 'fichier invalide')
        Test-InstalledAdminStatus -Path $path -ExpectedCompilations 1
        [IO.File]::ReadAllText($dll) | Should -BeExactly 'fichier invalide'
        Remove-Item -LiteralPath $dll
        Test-InstalledAdminStatus -Path $path -ExpectedCompilations 1
        $dll | Should -Not -Exist
    }

    It 'sauvegarde et restaure les fichiers administrateur lors du remplacement' -Skip:(-not $IsWindows) {
        $null = New-Item -ItemType Directory -Path $script:Destination
        $path = Join-Path $script:Destination 'Microsoft.PowerShell_profile.ps1'
        $files = @("$path.admin.dll", "$path.admin.dll.sha256")
        foreach ($file in @($path) + $files) { [IO.File]::WriteAllText($file, 'original') }
        $lock = [IO.File]::Open($path, 'Open', 'Read', 'Read')
        try { $failed = Invoke-CaseInstaller @('--target', 'Current', '--force', '--verbose') }
        finally { $lock.Dispose() }
        $failed.Code | Should -Be 1
        $failed.Text | Should -Match 'Rolling back admin dll file'
        foreach ($file in $files) { [IO.File]::ReadAllText($file) | Should -BeExactly 'original' }
        $retry = Invoke-CaseInstaller @('--target', 'Current', '--force')
        $retry.Code | Should -Be 0 -Because $retry.Text
        foreach ($file in $files) {
            $backup = Get-ChildItem -LiteralPath $script:Destination -Filter "$([IO.Path]::GetFileName($file)).bak-*"
            $backup | Should -HaveCount 1
            [IO.File]::ReadAllText($backup.FullName) | Should -BeExactly 'original'
        }
    }

    It 'remplace les réglages locaux avec sauvegarde après accord (<Answer>, force <Force>)' -ForEach @(
        @{ Answer = 'n'; Force = $false; ExpectedCode = 3 }
        @{ Answer = 'Y'; Force = $false; ExpectedCode = 0 }
        @{ Answer = 'n'; Force = $true; ExpectedCode = 0 }
    ) {
        $localName = 'Microsoft.PowerShell_profile.local.ps1'
        $null = New-Item -ItemType Directory -Path $script:Destination
        $installed = Join-Path $script:Destination $localName
        Set-Content -LiteralPath $installed -Value '# chemins personnels'
        $originalHash = (Get-FileHash -LiteralPath $installed).Hash
        Set-Content -LiteralPath (Join-Path $caseDirectory 'confirmation.txt') -Value $Answer -NoNewline
        $options = @('--target', 'Current')
        if ($Force) { $options += '--force' }
        $preview = Invoke-CaseInstaller ($options + '--dry-run')
        $preview.Code | Should -Be 0 -Because $preview.Text
        $preview.Text | Should -Match 'Local settings action: replace'
        @(Get-ChildItem -LiteralPath $script:Destination -Force).Count | Should -Be 1
        (Get-FileHash -LiteralPath $installed).Hash | Should -Be $originalHash
        $result = Invoke-CaseInstaller $options
        $result.Code | Should -Be $ExpectedCode -Because $result.Text
        if ($Force) { $result.Text | Should -Not -Match 'overwrite the existing local settings' }
        else { $result.Text | Should -Match 'overwrite the existing local settings' }
        if ($ExpectedCode -eq 3) {
            @(Get-ChildItem -LiteralPath $script:Destination -Force).Count | Should -Be 1
            (Get-FileHash -LiteralPath $installed).Hash | Should -Be $originalHash
        }
        else {
            $backups = @(Get-ChildItem -LiteralPath $script:Destination -Filter "$localName.bak-*")
            $backups.Count | Should -Be 1
            (Get-FileHash -LiteralPath $backups[0].FullName).Hash | Should -Be $originalHash
            (Get-FileHash -LiteralPath $installed).Hash |
                Should -Be (Get-FileHash -LiteralPath (Join-Path $script:RepoRoot $localName)).Hash
            (Invoke-CaseInstaller $options).Code | Should -Be 0
            @(Get-ChildItem -LiteralPath $script:Destination -Filter "$localName.bak-*").Count | Should -Be 1
        }
    }

    It 'installe un profil personnalisé avec ou sans compagnon (<Name>)' -ForEach @(
        @{ Name = 'Initialize-PsmuxWorkspace.ps1'; HasCompanion = $true }
        @{ Name = 'psmux-init.ps1'; HasCompanion = $true }
        @{ Name = 'Initialize-PsmuxWorkspace.ps1'; HasCompanion = $false }
    ) {
        $customProfile = Join-Path $caseDirectory 'custom.ps1'
        $customCompanion = Join-Path $caseDirectory $Name
        Set-Content -LiteralPath $customProfile -Value '# Profil personnalisé'
        if ($HasCompanion) {
            Set-Content -LiteralPath $customCompanion -Value '# Compagnon personnalisé'
        }
        $result = & $script:PwshExecutable -NoProfile -NonInteractive -File $script:InstallHarness `
            $script:Installer $script:Destination $caseDirectory --profile custom.ps1 --target All --force 2>&1

        $LASTEXITCODE | Should -Be 0 -Because ($result -join [Environment]::NewLine)
        (Get-FileHash -LiteralPath (Join-Path $script:Destination 'profile.ps1')).Hash |
            Should -Be (Get-FileHash -LiteralPath $customProfile).Hash
        (Join-Path $script:Destination 'Microsoft.PowerShell_profile.local.ps1') | Should -Not -Exist
        $targetCompanion = Join-Path $script:Destination $Name
        if ($HasCompanion) {
            (Get-FileHash -LiteralPath $targetCompanion).Hash | Should -Be (Get-FileHash -LiteralPath $customCompanion).Hash
        }
        else {
            $targetCompanion | Should -Not -Exist
        }
    }

    It 'refuse le paquet du dépôt quand un fichier requis manque (<Missing>)' -ForEach @(
        @{ Missing = 'companion' }
        @{ Missing = 'local settings' }
    ) {
        $incompletePackage = Join-Path $caseDirectory 'package'
        $packageTools = Join-Path $incompletePackage 'tools'
        $null = New-Item -ItemType Directory -Path $packageTools
        $incompleteInstaller = Join-Path $packageTools 'Install-Profile.ps1'
        Copy-Item -LiteralPath $script:Installer -Destination $incompleteInstaller
        Set-Content -LiteralPath (Join-Path $incompletePackage 'Microsoft.PowerShell_profile.ps1') -Value '# Profil'
        if ($Missing -eq 'local settings') {
            Set-Content -LiteralPath (Join-Path $packageTools 'Initialize-PsmuxWorkspace.ps1') -Value '# Compagnon'
        }
        $result = & $script:PwshExecutable -NoProfile -NonInteractive -File $script:InstallHarness `
            $incompleteInstaller $script:Destination $caseDirectory --target Current --force 2>&1

        $LASTEXITCODE | Should -Be 1 -Because ($result -join [Environment]::NewLine)
        ($result -join [Environment]::NewLine) | Should -Match "Required $Missing file does not exist"
        $script:Destination | Should -Not -Exist
    }

    It 'protège le profil existant lorsque le chemin du compagnon est un répertoire' {
        $companionDirectory = Join-Path $script:Destination 'Initialize-PsmuxWorkspace.ps1'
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
        $existingCompanion = Join-Path $script:Destination 'Initialize-PsmuxWorkspace.ps1'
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
            $backup = Get-ChildItem -LiteralPath $script:Destination -Filter 'Initialize-PsmuxWorkspace.ps1.bak-*'
            Get-Content -LiteralPath $backup.FullName | Should -BeExactly '# Compagnon existant'
        }
    }

    It 'restaure le compagnon et les réglages locaux si le profil est verrouillé (<HasPreviousCompanion>)' -ForEach @(
        @{ HasPreviousCompanion = $true; FileCount = 3 }
        @{ HasPreviousCompanion = $false; FileCount = 1 }
    ) {
        $null = New-Item -ItemType Directory -Path $script:Destination
        $existingProfile = Join-Path $script:Destination 'Microsoft.PowerShell_profile.ps1'
        $existingCompanion = Join-Path $script:Destination 'Initialize-PsmuxWorkspace.ps1'
        $localName = 'Microsoft.PowerShell_profile.local.ps1'
        $localTarget = Join-Path $script:Destination $localName
        Set-Content -LiteralPath $existingProfile -Value '# Profil existant'
        if ($HasPreviousCompanion) {
            Set-Content -LiteralPath $existingCompanion -Value '# Compagnon existant'
            Set-Content -LiteralPath $localTarget -Value '# Chemins personnels'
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
        ($result -join [Environment]::NewLine) | Should -Not -Match 'Rollback failed'
        Get-Content -LiteralPath $existingProfile | Should -BeExactly '# Profil existant'
        if ($HasPreviousCompanion) {
            Get-Content -LiteralPath $existingCompanion | Should -BeExactly '# Compagnon existant'
            Get-Content -LiteralPath $localTarget | Should -BeExactly '# Chemins personnels'
        }
        else {
            $existingCompanion | Should -Not -Exist
            $localTarget | Should -Not -Exist
        }
        @(Get-ChildItem -LiteralPath $script:Destination -Force).Count | Should -Be $FileCount
        $retry = Invoke-CaseInstaller @('--target', 'Current', '--force')
        $retry.Code | Should -Be 0 -Because $retry.Text
        (Get-FileHash -LiteralPath $existingProfile).Hash |
            Should -Be (Get-FileHash -LiteralPath (Join-Path $script:RepoRoot 'Microsoft.PowerShell_profile.ps1')).Hash
        (Get-FileHash -LiteralPath $existingCompanion).Hash |
            Should -Be (Get-FileHash -LiteralPath (Join-Path $script:RepoRoot 'tools/Initialize-PsmuxWorkspace.ps1')).Hash
        (Get-FileHash -LiteralPath $localTarget).Hash |
            Should -Be (Get-FileHash -LiteralPath (Join-Path $script:RepoRoot $localName)).Hash
    }
}
