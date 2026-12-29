<#
.SYNOPSIS
    Profil utilisateur pour PowerShell 7.

.DESCRIPTION
    Template maintenable pour le profil « Current User, Current Host ».

    Emplacement résolu par PowerShell :
        $PROFILE.CurrentUserCurrentHost

    Rechargement : . Import-PowerShellProfile (point initial obligatoire).
    Automatisation : pwsh -NoProfile ; ne pas dépendre d'un profil utilisateur.
    Qualité : scripts PSScriptAnalyzer/Pester séparés, jamais installés au démarrage.

    Principes :
    - garder le démarrage rapide ;
    - isoler les personnalisations facultatives ;
    - éviter les préférences globales susceptibles de casser des modules ;
    - ne stocker aucun mot de passe, jeton ou secret dans ce fichier.
#>

# =============================================================================
# 0. Garde d’exécution interactive
# =============================================================================

function Test-ProfileInteractiveSession {
    <#
    .SYNOPSIS
        Détecte de manière conservatrice une console destinée à l'interaction.
    .DESCRIPTION
        Ce n'est pas une frontière de sécurité. Pour les automatisations, employer
        pwsh -NoProfile. POWERSHELL_PROFILE_SKIP_INTERACTIVE=1 désactive explicitement
        le profil interactif, y compris lors d'un chargement manuel.
    #>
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

if (-not (Test-ProfileInteractiveSession)) {
    Remove-Item -Path Function:\Test-ProfileInteractiveSession -ErrorAction SilentlyContinue
    return
}

# PowerShell charge AllHosts avant CurrentHost. Consommer le marqueur une seule fois.
if ($PSCommandPath -eq $PROFILE.CurrentUserCurrentHost -and
    (Get-Variable -Name ProfileAllHostsStartup -ValueOnly -ErrorAction Ignore) -eq $PROFILE.CurrentUserAllHosts -and
    $PROFILE.CurrentUserAllHosts) {
    Remove-Variable -Name ProfileAllHostsStartup
    if ((Get-FileHash -LiteralPath $PSCommandPath).Hash -eq (Get-FileHash -LiteralPath $PROFILE.CurrentUserAllHosts).Hash) {
        return
    }
}
if ($PSCommandPath -eq $PROFILE.CurrentUserAllHosts) { Set-Variable -Name ProfileAllHostsStartup -Value $PSCommandPath }

# =============================================================================
# 1. Initialisation
# =============================================================================

if ($PSVersionTable.PSVersion.Major -lt 7) {
    Write-Warning 'Ce profil est conçu pour PowerShell 7 ou une version ultérieure.'
    return
}


# Le dictionnaire automatique est propre à cette invocation, même en dot-sourcing.
$PSBoundParameters['ProfileLoadTimer'] = [System.Diagnostics.Stopwatch]::StartNew()

# Les outils natifs modernes, dont WinGet, émettent leur sortie en UTF-8. Les
# trois réglages doivent rester cohérents pour éviter un décodage CP850 des
# caractères accentués lorsqu'une commande native traverse PowerShell.
function Initialize-ProfileEncoding {
    <#
    .SYNOPSIS
        Harmonise l'encodage natif UTF-8 du terminal et de PowerShell.
    #>
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '',
        Justification = 'OutputEncoding est la seule préférence globale intentionnelle ; cohérence UTF-8 des commandes natives.')]
    [CmdletBinding()]
    param()

    try {
        $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
        [Console]::InputEncoding = $utf8NoBom
        [Console]::OutputEncoding = $utf8NoBom
        $global:OutputEncoding = $utf8NoBom
    }
    catch {
        Write-Verbose "Impossible d'initialiser l'encodage UTF-8 du terminal : $_"
    }
    finally {
        Remove-Variable -Name utf8NoBom -ErrorAction SilentlyContinue
    }
}
Initialize-ProfileEncoding


# Ne pas activer globalement Set-StrictMode ni définir
# $ErrorActionPreference = 'Stop' dans un profil interactif :
# ces réglages peuvent modifier le comportement de modules tiers.


# =============================================================================
# 2. Pré-Requis
# =============================================================================

# Ces fonctions sont volontairement exécutées à la demande. Les appeler
# automatiquement au chargement du profil ralentirait chaque ouverture de shell
# et pourrait déclencher une élévation de privilèges ou remplacer l'exécutable
# PowerShell utilisé par la session courante.

function Get-ProfileWinGetPath {
    <#
    .SYNOPSIS
        Retourne le chemin de l'exécutable WinGet disponible.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    $wingetCommand = Get-Command -Name 'winget.exe' -CommandType Application `
        -ErrorAction SilentlyContinue |
        Select-Object -First 1

    if ($null -ne $wingetCommand) {
        return $wingetCommand.Source
    }

    if ($env:LOCALAPPDATA) {
        $wingetAliasPath = Join-Path -Path $env:LOCALAPPDATA `
            -ChildPath 'Microsoft\WindowsApps\winget.exe'

        if (Test-Path -LiteralPath $wingetAliasPath -PathType Leaf) {
            return $wingetAliasPath
        }
    }

    return $null
}


function Invoke-ProfileWinGetCommand {
    <#
    .SYNOPSIS
        Exécute WinGet en préservant chaque argument et retourne son code de sortie.
    .DESCRIPTION
        -WhatIf ne lance aucun processus. Un refus retourne $null, jamais un faux
        code de succès. La sortie visible reste attachée au terminal ; le mode
        silencieux draine stdout et stderr simultanément pour éviter un blocage.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)]
        # Une chaîne vide est un argument natif valide, distinct d'une liste nulle.
        [AllowEmptyString()]
        [ValidateNotNull()]
        [string[]] $ArgumentList,

        [switch] $Quiet
    )

    if (-not $PSCmdlet.ShouldProcess('WinGet', ($ArgumentList -join ' '))) {
        return $null
    }

    $wingetPath = Get-ProfileWinGetPath
    if ([string]::IsNullOrWhiteSpace($wingetPath)) {
        throw 'WinGet est introuvable. Exécutez Update-WinGetPrerequisite.'
    }

    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $wingetPath
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = [bool] $Quiet
    $startInfo.RedirectStandardOutput = [bool] $Quiet
    $startInfo.RedirectStandardError = [bool] $Quiet
    $startInfo.WorkingDirectory = $ExecutionContext.SessionState.Path.CurrentFileSystemLocation.Path
    foreach ($argument in $ArgumentList) {
        $startInfo.ArgumentList.Add($argument)
    }

    $process = [System.Diagnostics.Process]::new()
    $process.StartInfo = $startInfo
    $started = $false
    try {
        $started = $process.Start()
        if (-not $started) {
            throw "Impossible de démarrer '$wingetPath'."
        }
        if ($Quiet) {
            $outputTask = $process.StandardOutput.BaseStream.CopyToAsync([System.IO.Stream]::Null)
            $errorTask = $process.StandardError.BaseStream.CopyToAsync([System.IO.Stream]::Null)
        }
        # Une attente .NET infinie empêcherait PowerShell de traiter Ctrl+C.
        while (-not $process.WaitForExit(200)) { }
        if ($Quiet) {
            $streams = [System.Threading.Tasks.Task]::WhenAll($outputTask, $errorTask)
            while (-not $streams.Wait(200)) { }
        }
        return [int] $process.ExitCode
    }
    finally {
        try {
            if ($started -and -not $process.HasExited) {
                try { $process.Kill($true) }
                catch [System.InvalidOperationException] {
                    if (-not $process.HasExited) { throw }
                }
                $process.WaitForExit()
            }
        }
        finally { $process.Dispose() }
    }
}


function Get-ProfileWinGetClientModule {
    [CmdletBinding()]
    param([version] $RequiredVersion)

    $requirements = @{
        'Get-WinGetPackage' = 'Id', 'Source', 'MatchOption', 'ErrorAction'
        'Find-WinGetPackage' = 'Id', 'Source', 'MatchOption', 'ErrorAction'
        'Repair-WinGetPackageManager' = 'Force', 'Latest', 'ErrorAction'
    }
    $candidates = Get-Module -ListAvailable -Name Microsoft.WinGet.Client |
        Where-Object {
            $_.Guid -eq 'e11157e2-cd24-4250-83b8-c6654ea4926a' -and
            ([string] $_.RepositorySourceLocation).TrimEnd('/') -eq 'https://www.powershellgallery.com/api/v2' -and
            (-not $RequiredVersion -or $_.Version -eq $RequiredVersion)
        } | Sort-Object Version -Descending
    foreach ($candidate in $candidates) {
        try {
            $module = Import-Module -Name $candidate.Path -PassThru -Scope Local -ErrorAction Stop
            $compatible = $true
            foreach ($name in $requirements.Keys) {
                $command = $module.ExportedCommands[$name]
                if (-not $command -or $command.CommandType -ne 'Cmdlet' -or
                    $command.Source -ne 'Microsoft.WinGet.Client' -or
                    @($requirements[$name] | Where-Object { -not $command.Parameters.ContainsKey($_) }).Count) {
                    $compatible = $false
                    break
                }
            }
            if ($compatible) { return $module }
        }
        catch { Write-Verbose "Module WinGet $($candidate.Version) indisponible : $($_.Exception.Message)" }
    }
}


function Get-ProfileWinGetInstalledPackage {
    <#
    .SYNOPSIS
        Retourne le package installé correspondant exactement à un identifiant.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $PackageId
    )

    $module = Get-ProfileWinGetClientModule
    if (-not $module) { throw "Microsoft.WinGet.Client incompatible ou absent. Exécutez Update-WinGetPrerequisite." }

    return & $module.ExportedCommands['Get-WinGetPackage'] `
        -Id $PackageId `
        -Source 'winget' `
        -MatchOption EqualsCaseInsensitive `
        -ErrorAction Stop |
        Where-Object Id -EQ $PackageId |
        Select-Object -First 1
}


function Get-ProfileWinGetAvailableVersion {
    <#
    .SYNOPSIS
        Retourne la dernière version publiée d'un package WinGet.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $PackageId
    )

    $module = Get-ProfileWinGetClientModule
    if (-not $module) { throw "Microsoft.WinGet.Client incompatible ou absent. Exécutez Update-WinGetPrerequisite." }

    $package = & $module.ExportedCommands['Find-WinGetPackage'] `
        -Id $PackageId `
        -Source 'winget' `
        -MatchOption EqualsCaseInsensitive `
        -ErrorAction Stop |
        Where-Object Id -EQ $PackageId |
        Select-Object -First 1

    if ($null -eq $package -or [string]::IsNullOrWhiteSpace($package.Version)) {
        throw "Le package WinGet '$PackageId' est introuvable dans la source winget."
    }

    return [string] $package.Version
}


function Test-ProfileInsidePsmux {
    <#
    .SYNOPSIS
        Indique si la session PowerShell courante est hébergée par psmux.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    if (
        $env:PSMUX_ACTIVE -eq '1' -or
        -not [string]::IsNullOrWhiteSpace($env:PSMUX_SESSION)
    ) {
        return $true
    }

    return (
        -not [string]::IsNullOrWhiteSpace($env:TMUX) -and
        $env:TMUX -match '(?i)psmux'
    )
}


function Get-ProfilePsmuxPackageDirectory {
    <#
    .SYNOPSIS
        Retourne les répertoires du package portable WinGet de psmux.
    #>
    [CmdletBinding()]
    [OutputType([System.IO.DirectoryInfo])]
    param()

    if ([string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
        return
    }

    $packagesDirectory = Join-Path -Path $env:LOCALAPPDATA `
        -ChildPath 'Microsoft\WinGet\Packages'

    if (-not (Test-Path -LiteralPath $packagesDirectory -PathType Container)) {
        return
    }

    Get-ChildItem `
        -LiteralPath $packagesDirectory `
        -Directory `
        -Filter 'marlocarlo.psmux_*' `
        -ErrorAction SilentlyContinue |
        Sort-Object -Property LastWriteTimeUtc -Descending
}


function Get-ProfilePsmuxExecutablePath {
    <#
    .SYNOPSIS
        Retourne le chemin réel de psmux.exe installé par WinGet.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    foreach ($packageDirectory in @(Get-ProfilePsmuxPackageDirectory)) {
        $candidate = Join-Path -Path $packageDirectory.FullName `
            -ChildPath 'psmux.exe'

        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            return $candidate
        }
    }

    $psmuxCommand = Get-Command -Name 'psmux.exe' -CommandType Application `
        -ErrorAction SilentlyContinue |
        Select-Object -First 1

    if ($null -ne $psmuxCommand) {
        return $psmuxCommand.Source
    }

    return $null
}


function Get-ProfilePsmuxInstalledVersion {
    <#
    .SYNOPSIS
        Lit la version du véritable exécutable psmux installé.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    $psmuxPath = Get-ProfilePsmuxExecutablePath

    if ([string]::IsNullOrWhiteSpace($psmuxPath)) {
        return $null
    }

    if (
        Get-Variable -Name PSNativeCommandUseErrorActionPreference `
            -ErrorAction SilentlyContinue
    ) {
        $PSNativeCommandUseErrorActionPreference = $false
    }

    $versionOutput = (& $psmuxPath --version 2>$null | Out-String).Trim()

    if ($LASTEXITCODE -ne 0) {
        return $null
    }

    if (
        $versionOutput -match
        '(?<!\d)(?<Version>\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.-]+)?)(?!\d)'
    ) {
        return $Matches.Version
    }

    return $null
}


function Get-ProfilePsmuxProcess {
    <#
    .SYNOPSIS
        Retourne uniquement les processus appartenant aux packages WinGet de psmux.
    .DESCRIPTION
        Aucun repli sur le seul nom du processus. Un chemin inaccessible bloque
        la maintenance plutôt que d'autoriser un arrêt aveugle. Une installation
        psmux extérieure à ces répertoires n'est jamais ciblée.
    #>
    [CmdletBinding()]
    [OutputType([System.Diagnostics.Process])]
    param()

    $packageDirectories = @(
        Get-ProfilePsmuxPackageDirectory | ForEach-Object {
            [System.IO.Path]::GetFullPath($_.FullName).TrimEnd([char[]]@('\', '/')) +
                [System.IO.Path]::DirectorySeparatorChar
        }
    )
    if ($packageDirectories.Count -eq 0) { return }

    foreach ($process in @(Get-Process -Name 'psmux', 'pmux', 'tmux' -ErrorAction SilentlyContinue)) {
        try {
            $processPath = $process.Path
            if ([string]::IsNullOrWhiteSpace($processPath)) {
                throw 'Chemin inaccessible.'
            }
            $fullProcessPath = [System.IO.Path]::GetFullPath($processPath)
        }
        catch {
            throw (
                "Impossible de vérifier le chemin du processus $($process.Id) " +
                "($($process.ProcessName)). Aucun arrêt aveugle n'est autorisé. " +
                'Fermez ou identifiez manuellement ce processus avant de réessayer.'
            )
        }

        foreach ($packageDirectory in $packageDirectories) {
            if ($fullProcessPath.StartsWith($packageDirectory, [System.StringComparison]::OrdinalIgnoreCase)) {
                $process
                break
            }
        }
    }
}


function Stop-ProfilePsmuxProcess {
    <#
    .SYNOPSIS
        Arrête, après confirmation, les seuls processus du package WinGet de psmux.
    .DESCRIPTION
        Les shells et programmes des sessions ciblées peuvent être interrompus.
        Aucun appel global à kill-server ; aucun nouveau processus n'est ajouté
        silencieusement à la liste autorisée pendant l'arrêt.
        Retourne $false en cas de simulation ou de refus ; $true si le package est libre.
    .PARAMETER Force
        Supprime la confirmation supplémentaire d'arrêt, sauf -Confirm explicite.
        Ne contourne jamais -WhatIf, la vérification des chemins ni le refus d'un
        arrêt depuis une session psmux.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    [OutputType([bool])]
    param([switch] $Force)

    if (-not $WhatIfPreference -and (Test-ProfileInsidePsmux)) {
        throw 'La session courante est exécutée dans psmux. Utilisez une fenêtre PowerShell extérieure à psmux.'
    }

    $targets = @(Get-ProfilePsmuxProcess)
    if ($targets.Count -eq 0) { return $true }

    # L'arrêt exige un consentement distinct de celui d'une mise à jour globale.
    # La préférence est locale à cette fonction, jamais globale à la session.
    if (-not $PSBoundParameters.ContainsKey('Confirm')) {
        $ConfirmPreference = if ($Force) { 'None' } else { 'High' }
    }
    $description = ($targets | ForEach-Object { "$($_.ProcessName) (PID $($_.Id))" }) -join ', '
    if (-not $PSCmdlet.ShouldProcess($description, 'Arrêter psmux et interrompre les shells/programmes de ces sessions')) {
        return $false
    }

    foreach ($process in $targets) {
        # L'objet Process conserve l'identité sélectionnée ; pas de recherche par nom.
        if (-not $process.HasExited) {
            Stop-Process -InputObject $process -Force -Confirm:$false -ErrorAction Stop
            if (-not $process.HasExited) {
                Wait-Process -InputObject $process -Timeout 10 -ErrorAction Stop
            }
        }
    }

    $remainingProcesses = @(Get-ProfilePsmuxProcess)
    if ($remainingProcesses.Count -gt 0) {
        throw (
            'Des processus verrouillent encore le package psmux, ou de nouvelles ' +
            'sessions ont été ouvertes. Elles ne seront pas arrêtées sans nouvelle autorisation.'
        )
    }
    # Temps de libération des images exécutables du package portable sous Windows.
    Start-Sleep -Milliseconds 1500
    return $true
}


function Assert-ProfilePsmuxUpdateReady {
    <#
    .SYNOPSIS
        Vérifie et, après autorisation, libère le package portable de psmux.
    .DESCRIPTION
        Retourne $false si l'opération est refusée ou simulée. Les appelants
        doivent impérativement vérifier ce résultat avant de lancer WinGet.
    #>
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseApprovedVerbs', '',
        Justification = 'Nom public conservé pour compatibilité avec le profil existant.')]
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    [OutputType([bool])]
    param([switch] $Force)

    if (-not $WhatIfPreference -and (Test-ProfileInsidePsmux)) {
        throw 'La session courante est exécutée dans psmux. Utilisez une fenêtre PowerShell extérieure à psmux.'
    }
    if (-not $PSCmdlet.ShouldProcess('Package WinGet psmux', 'Vérifier et libérer les exécutables verrouillés')) {
        return $false
    }

    # Ne pas transmettre -Confirm:$false : l'arrêt a son propre consentement.
    return Stop-ProfilePsmuxProcess -Force:$Force -WhatIf:$WhatIfPreference
}


function Invoke-ProfilePsmuxPackageMaintenance {
    <#
    .SYNOPSIS
        Installe ou met à jour psmux, avec réparation forcée uniquement sur demande.
    .DESCRIPTION
        Compare des versions sémantiques et contrôle le binaire après WinGet.
        Refuse toute rétrogradation. Une incohérence entre le catalogue local
        WinGet et le binaire nécessite -Repair. La version cible est explicite.
        -WhatIf reste hors ligne et ne charge aucune dépendance WinGet.
    .PARAMETER Force
        Autorise l'arrêt des sessions sans confirmation supplémentaire. Ce n'est
        pas le --force de WinGet et cela ne désactive jamais -WhatIf.
    .PARAMETER Repair
        Demande explicitement une réinstallation avec winget install --force.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param([switch] $Force, [switch] $Repair)

    $packageId = 'marlocarlo.psmux'
    if ($WhatIfPreference) {
        [void] $PSCmdlet.ShouldProcess($packageId,
            'Évaluer puis installer/mettre à jour psmux ; réparation uniquement avec -Repair (simulation hors ligne)')
        return
    }
    if (Test-ProfileInsidePsmux) {
        throw 'La session courante est exécutée dans psmux. Utilisez une fenêtre PowerShell extérieure à psmux.'
    }

    $availableVersion = Get-ProfileWinGetAvailableVersion -PackageId $packageId
    $installedVersion = Get-ProfilePsmuxInstalledVersion
    try {
        $targetVersion = [System.Management.Automation.SemanticVersion]::Parse(
            $availableVersion.Trim().TrimStart([char[]]@('v', 'V'))
        )
        $actualVersion = if (-not [string]::IsNullOrWhiteSpace($installedVersion)) {
            [System.Management.Automation.SemanticVersion]::Parse(
                $installedVersion.Trim().TrimStart([char[]]@('v', 'V'))
            )
        }
        else { $null }
    }
    catch {
        throw "Une version psmux n'est pas interprétable (installée : '$installedVersion', disponible : '$availableVersion'). Aucune modification."
    }

    if ($null -ne $actualVersion -and $actualVersion -gt $targetVersion) {
        throw "Rétrogradation de psmux refusée : $installedVersion est plus récente que $availableVersion."
    }
    if ($null -ne $actualVersion -and $actualVersion -eq $targetVersion -and -not $Repair) {
        Write-Verbose "psmux est déjà à jour ($installedVersion)."
        return
    }

    $installedPackage = Get-ProfileWinGetInstalledPackage -PackageId $packageId
    $repairRequired = (
        $null -ne $installedPackage -and
        ($null -eq $actualVersion -or -not $installedPackage.IsUpdateAvailable)
    )
    if ($repairRequired -and -not $Repair) {
        throw (
            'État psmux incohérent ou mise à jour non proposée par WinGet. Aucune réparation forcée automatique. ' +
            'Vérifiez notamment les versions et les épinglages, puis utilisez Update-PsmuxPrerequisite -Repair si approprié.'
        )
    }

    $verb = if ($Repair -or $null -eq $installedPackage) { 'install' } else { 'upgrade' }
    $action = if ($Repair) { 'Réinstaller explicitement avec --force' } elseif ($verb -eq 'install') { 'Installer' } else { 'Mettre à jour' }
    if (-not $PSCmdlet.ShouldProcess("$packageId -> $availableVersion", $action)) { return }

    if (-not (Assert-ProfilePsmuxUpdateReady -Force:$Force -Confirm:$false)) {
        throw "Maintenance psmux annulée : l'arrêt des sessions n'a pas été autorisé."
    }

    $arguments = @(
        $verb
        '--id', $packageId
        '--exact'
        '--source', 'winget'
        '--version', $availableVersion
        '--silent'
        '--accept-package-agreements'
        '--accept-source-agreements'
        '--disable-interactivity'
    )
    if ($Repair) { $arguments += '--force' }

    $exitCode = Invoke-ProfileWinGetCommand -ArgumentList $arguments -Confirm:$false
    if ($null -eq $exitCode) { throw 'Maintenance psmux annulée avant exécution de WinGet.' }

    $currentVersion = Get-ProfilePsmuxInstalledVersion
    $currentSemanticVersion = $null
    if (-not [string]::IsNullOrWhiteSpace($currentVersion)) {
        [void] [System.Management.Automation.SemanticVersion]::TryParse(
            $currentVersion.Trim().TrimStart([char[]]@('v', 'V')), [ref] $currentSemanticVersion
        )
    }
    if ($null -ne $currentSemanticVersion -and $currentSemanticVersion -eq $targetVersion) {
        if ($exitCode -ne 0) {
            Write-Warning "psmux est à la version attendue ($currentVersion), malgré le code WinGet $exitCode. Consultez les journaux WinGet."
        }
        Write-Verbose "Version réelle de psmux vérifiée : $currentVersion."
        return
    }

    $diagnostic = if ($exitCode -eq -1978335150) {
        "Échec de l'installation portable WinGet (0x8A150052, code $exitCode)"
    }
    else { "WinGet a terminé (code $exitCode)" }
    throw (
        "$diagnostic. psmux.exe n'est pas à la version attendue " +
        "($availableVersion). Version réelle : '$currentVersion'. " +
        'Vérifiez les journaux ; utilisez -Repair uniquement après examen.'
    )
}


function Invoke-ProfileWinGetPackageMaintenance {
    <#
    .SYNOPSIS
        Installe ou met à jour un prérequis WinGet après autorisation.
    .DESCRIPTION
        Les épinglages WinGet sont respectés : aucun --include-pinned implicite.
        -Force et -Repair concernent uniquement psmux.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('PowerShell', 'Fastfetch', 'Fzf', 'Zoxide', 'Psmux')]
        [string] $Name,
        [switch] $Force,
        [switch] $Repair
    )

    if ($Repair -and $Name -ne 'Psmux') { throw '-Repair est réservé à psmux.' }
    if ($WhatIfPreference) {
        [void] $PSCmdlet.ShouldProcess($Name, 'Installer ou mettre à jour le prérequis WinGet (simulation hors ligne)')
        return
    }
    if ($Name -eq 'Psmux') {
        Invoke-ProfilePsmuxPackageMaintenance -Force:$Force -Repair:$Repair
        return
    }

    $packageId = switch ($Name) {
        'PowerShell' { 'Microsoft.PowerShell' }
        'Fastfetch' { 'Fastfetch-cli.Fastfetch' }
        'Fzf' { 'junegunn.fzf' }
        'Zoxide' { 'ajeetdsouza.zoxide' }
    }
    $installedPackage = Get-ProfileWinGetInstalledPackage -PackageId $packageId
    if ($null -ne $installedPackage -and -not $installedPackage.IsUpdateAvailable) {
        Write-Verbose "'$Name' n'a pas de mise à jour proposée ($($installedPackage.InstalledVersion))."
        return
    }
    $verb = if ($null -eq $installedPackage) { 'install' } else { 'upgrade' }
    if (-not $PSCmdlet.ShouldProcess($packageId, "$verb via WinGet")) { return }

    $arguments = @(
        $verb
        '--id', $packageId
        '--exact'
        '--source', 'winget'
        '--silent'
        '--accept-package-agreements'
        '--accept-source-agreements'
        '--disable-interactivity'
    )
    if ($verb -eq 'upgrade') { $arguments += '--include-unknown' }

    $exitCode = Invoke-ProfileWinGetCommand -ArgumentList $arguments -Confirm:$false
    if ($null -eq $exitCode) { throw "Maintenance '$Name' annulée avant exécution de WinGet." }
    # Codes WinGet : déjà installé, aucune mise à jour, version non plus récente.
    $acceptedCodes = if ($verb -eq 'install') { @(0, -1978335135) } else { @(0, -1978335189, -1978335153) }
    if ($exitCode -notin $acceptedCodes) {
        throw "Échec de la maintenance '$Name' avec WinGet (code $exitCode)."
    }
}


function Get-ProfileWinGetVersion {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string] $Path)

    $PSNativeCommandUseErrorActionPreference = $false
    $version = & $Path --version 2>$null | Select-Object -First 1 -Wait
    $exitCode = $LASTEXITCODE
    if ($exitCode -ne 0) { throw "winget --version a échoué (code $exitCode)." }
    if ([string]::IsNullOrWhiteSpace($version)) { throw 'winget --version a renvoyé une version vide.' }
    $version.Trim()
}


function Update-WinGetPrerequisite {
    <#
    .SYNOPSIS
        Installe WinGet s'il est absent, sinon le met à jour.

    .DESCRIPTION
        Utilise le module officiel Microsoft.WinGet.Client et la commande
        Repair-WinGetPackageManager pour installer ou réparer la dernière
        version stable disponible de WinGet.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param()

    if ($WhatIfPreference) {
        [void] $PSCmdlet.ShouldProcess('WinGet et Microsoft.WinGet.Client',
            'Installer/mettre à jour le client puis réparer WinGet vers la version stable (simulation hors ligne)')
        return
    }
    if (-not $IsWindows) {
        throw 'WinGet ne peut être installé que sous Windows.'
    }

    if (-not $PSCmdlet.ShouldProcess('WinGet et Microsoft.WinGet.Client',
        'Installer le client si nécessaire puis installer/réparer la dernière version stable de WinGet')) {
        return
    }

    $previousWingetPath = Get-ProfileWinGetPath
    $previousVersion = $null
    if (-not [string]::IsNullOrWhiteSpace($previousWingetPath)) {
        try { $previousVersion = Get-ProfileWinGetVersion -Path $previousWingetPath }
        catch {
            $probeError = $_
            Write-Verbose "Version WinGet avant réparation indisponible : $($probeError.Exception.Message)"
        }
    }

    $module = Get-ProfileWinGetClientModule
    if (-not $module) {
        $referenceVersion = [version] '1.29.380'
        $repository = Get-PSRepository -Name PSGallery -ErrorAction Stop
        if ($repository.SourceLocation.TrimEnd('/') -ne 'https://www.powershellgallery.com/api/v2') {
            throw 'La source PSGallery configurée ne correspond pas au dépôt officiel.'
        }
        $nugetProvider = Get-PackageProvider -Name NuGet -ListAvailable `
            -ErrorAction SilentlyContinue |
            Sort-Object -Property Version -Descending |
            Select-Object -First 1

        if ($null -eq $nugetProvider) {
            $null = Install-PackageProvider -Name NuGet -Scope CurrentUser `
                -Force -Confirm:$false -ErrorAction Stop
        }

        Install-Module -Name Microsoft.WinGet.Client -RequiredVersion $referenceVersion `
            -Repository PSGallery `
            -Scope CurrentUser `
            -Force `
            -Confirm:$false `
            -ErrorAction Stop

        $module = Get-ProfileWinGetClientModule -RequiredVersion $referenceVersion
        if (-not $module) { throw "La version WinGet de référence $referenceVersion reste inutilisable." }
    }

    $null = & $module.ExportedCommands['Repair-WinGetPackageManager'] -Force -Latest -ErrorAction Stop

    $currentWingetPath = Get-ProfileWinGetPath

    if ([string]::IsNullOrWhiteSpace($currentWingetPath)) {
        throw (
            'WinGet a été installé ou réparé, mais winget.exe reste ' +
            'introuvable dans la session courante.'
        )
    }

    $currentVersion = Get-ProfileWinGetVersion -Path $currentWingetPath

    if ($null -eq $previousVersion) {
        Write-Verbose "WinGet est disponible ($currentVersion)."
    }
    elseif ($previousVersion -ne $currentVersion) {
        Write-Verbose (
            "WinGet a été mis à jour : $previousVersion -> $currentVersion."
        )
    }
    else {
        Write-Verbose "WinGet est déjà à jour ($currentVersion)."
    }
}


function Update-PowerShellPrerequisite {
    <#
    .SYNOPSIS
        Installe ou met à jour WinGet puis PowerShell 7, après autorisation.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param()

    if ($PSCmdlet.ShouldProcess('WinGet et PowerShell 7', 'Installer ou mettre à jour les prérequis')) {
        Update-WinGetPrerequisite -Confirm:$false
        Invoke-ProfileWinGetPackageMaintenance -Name 'PowerShell' -Confirm:$false
    }
}


function Update-FastfetchPrerequisite {
    <#
    .SYNOPSIS
        Installe ou met à jour WinGet puis fastfetch, après autorisation.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param()

    if ($PSCmdlet.ShouldProcess('WinGet et fastfetch', 'Installer ou mettre à jour les prérequis')) {
        Update-WinGetPrerequisite -Confirm:$false
        Invoke-ProfileWinGetPackageMaintenance -Name 'Fastfetch' -Confirm:$false
    }
}


function Update-FzfPrerequisite {
    <#
    .SYNOPSIS
        Prépare le module WinGet, répare WinGet puis installe ou met à jour fzf pour zi.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param()

    if ($PSCmdlet.ShouldProcess('WinGet et fzf',
        'Préparer le module, réparer WinGet et installer ou mettre à jour fzf')) {
        Update-WinGetPrerequisite -Confirm:$false
        Invoke-ProfileWinGetPackageMaintenance -Name 'Fzf' -Confirm:$false
    }
}


function Update-ZoxidePrerequisite {
    <#
    .SYNOPSIS
        Prépare le module WinGet, répare WinGet puis installe ou met à jour zoxide.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param()

    if ($PSCmdlet.ShouldProcess('WinGet et zoxide',
        'Préparer le module, réparer WinGet et installer ou mettre à jour zoxide')) {
        Update-WinGetPrerequisite -Confirm:$false
        Invoke-ProfileWinGetPackageMaintenance -Name 'Zoxide' -Confirm:$false
    }
}


function Update-PsmuxPrerequisite {
    <#
    .SYNOPSIS
        Installe ou met à jour WinGet puis psmux.
    .PARAMETER Force
        Supprime la confirmation supplémentaire d'arrêt des sessions psmux.
        Ne contourne ni -WhatIf, ni le consentement à la maintenance.
    .PARAMETER Repair
        Demande explicitement une réinstallation de psmux avec --force.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param([switch] $Force, [switch] $Repair)

    if (-not $WhatIfPreference -and (Test-ProfileInsidePsmux)) {
        throw 'La session courante est exécutée dans psmux. Utilisez une fenêtre PowerShell extérieure à psmux.'
    }
    if ($PSCmdlet.ShouldProcess('WinGet et psmux',
        'Installer/mettre à jour ; -Repair autorise une réinstallation, -Force autorise la fermeture des sessions')) {
        Update-WinGetPrerequisite -Confirm:$false
        Invoke-ProfilePsmuxPackageMaintenance -Force:$Force -Repair:$Repair -Confirm:$false
    }
}


function Update-PowerShellPrerequisites {
    <#
    .SYNOPSIS
        Prépare WinGet puis installe ou met à jour PowerShell 7, fastfetch, fzf, zoxide et psmux à la demande.
    .DESCRIPTION
        -WhatIf n'effectue aucun accès réseau ni changement. Les mises à jour
        réelles ne sont pas transactionnelles : un échec tardif n'annule pas les
        prérequis précédents. Exécuter depuis une fenêtre extérieure à psmux.
    .PARAMETER Force
        Supprime la confirmation supplémentaire d'arrêt des sessions psmux.
    .PARAMETER Repair
        Réinstalle explicitement psmux ; n'affecte pas les autres packages.
    #>
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '',
        Justification = 'Nom public historique conservé pour éviter une rupture des appels existants ; agrège plusieurs prérequis.')]
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param([switch] $Force, [switch] $Repair)

    if (-not $WhatIfPreference -and (Test-ProfileInsidePsmux)) {
        throw 'La session courante est exécutée dans psmux. Utilisez une fenêtre PowerShell extérieure à psmux.'
    }
    $action = 'Préparer le module, réparer WinGet, installer/mettre à jour ' +
        '(-Repair réinstalle psmux, -Force autorise la fermeture des sessions)'
    if ($PSCmdlet.ShouldProcess('WinGet, PowerShell 7, fastfetch, fzf, zoxide et psmux', $action)) {
        Update-WinGetPrerequisite -Confirm:$false
        Invoke-ProfileWinGetPackageMaintenance -Name 'PowerShell' -Confirm:$false
        Invoke-ProfileWinGetPackageMaintenance -Name 'Fastfetch' -Confirm:$false
        Invoke-ProfileWinGetPackageMaintenance -Name 'Fzf' -Confirm:$false
        Invoke-ProfileWinGetPackageMaintenance -Name 'Zoxide' -Confirm:$false
        Invoke-ProfileWinGetPackageMaintenance -Name 'Psmux' -Force:$Force -Repair:$Repair -Confirm:$false
    }
}


# =============================================================================
# 3. Éditeur par défaut
# =============================================================================

if ([string]::IsNullOrWhiteSpace($env:EDITOR)) {
    if (Get-Command -Name 'code' -CommandType Application -ErrorAction SilentlyContinue) {
        $env:EDITOR = 'code --wait'
    }
    elseif ($IsWindows) { $env:EDITOR = 'notepad.exe' }
}
if ([string]::IsNullOrWhiteSpace($env:VISUAL) -and -not [string]::IsNullOrWhiteSpace($env:EDITOR)) {
    $env:VISUAL = $env:EDITOR
}


# =============================================================================
# 4. Couleurs des fichiers affichés par Get-ChildItem
# =============================================================================

if (Get-Variable -Name PSStyle -ErrorAction SilentlyContinue) {
    $PSStyle.FileInfo.Extension['.md']       = $PSStyle.Foreground.BrightYellow
    $PSStyle.FileInfo.Extension['.markdown'] = $PSStyle.Foreground.BrightYellow
    $PSStyle.FileInfo.Extension['.mdx']      = $PSStyle.Foreground.BrightYellow

    $PSStyle.FileInfo.Extension['.yaml']     = $PSStyle.Foreground.Yellow
    $PSStyle.FileInfo.Extension['.yml']      = $PSStyle.Foreground.Yellow
    $PSStyle.FileInfo.Extension['.json']     = $PSStyle.Foreground.Yellow
    $PSStyle.FileInfo.Extension['.toml']     = $PSStyle.Foreground.Yellow

    $PSStyle.FileInfo.Extension['.csv']      = $PSStyle.Foreground.Cyan
    $PSStyle.FileInfo.Extension['.tsv']      = $PSStyle.Foreground.Cyan

    $PSStyle.FileInfo.Extension['.sh']       = $PSStyle.Foreground.BrightBlue
    $PSStyle.FileInfo.Extension['.bat']      = $PSStyle.Foreground.BrightBlue
}


# =============================================================================
# 5. PSReadLine
# =============================================================================

try {
    if (-not (Get-Module -Name PSReadLine)) {
        Get-Module -ListAvailable -Name PSReadLine |
            Sort-Object -Property Version -Descending |
            Select-Object -First 1 |
            ForEach-Object { Import-Module -Name $_.Path -Scope Local -ErrorAction Stop }
    }
    if (Get-Module -Name PSReadLine) {
        & {
            $setOptionCommand = Get-Command -Name Set-PSReadLineOption -ErrorAction Stop
            $psReadLineOptions = @{
                EditMode                      = 'Windows'
                HistoryNoDuplicates           = $true
                HistorySearchCursorMovesToEnd = $true
                BellStyle                     = 'None'
            }

            $supportsVirtualTerminal = (
                ($Host.UI.PSObject.Properties.Name -contains 'SupportsVirtualTerminal') -and
                $Host.UI.SupportsVirtualTerminal
            )

            # psmux conserve sa politique de prédiction. Le réglage allow-predictions
            # se gère dans sa configuration, pas dans ce profil.
            $configurePredictions = $supportsVirtualTerminal -and -not (Test-ProfileInsidePsmux)
            if (
                $configurePredictions -and
                $setOptionCommand.Parameters.ContainsKey('PredictionSource')
            ) {
                $psReadLineOptions.PredictionSource = 'History'
            }

            if (
                $configurePredictions -and
                $setOptionCommand.Parameters.ContainsKey('PredictionViewStyle')
            ) {
                $psReadLineOptions.PredictionViewStyle = 'InlineView'
            }

            Set-PSReadLineOption @psReadLineOptions

            Set-PSReadLineKeyHandler -Key UpArrow -Function HistorySearchBackward
            Set-PSReadLineKeyHandler -Key DownArrow -Function HistorySearchForward

            # Variante facultative :
            # Set-PSReadLineKeyHandler -Key Tab -Function MenuComplete
        }
    }
}
catch {
    Write-Warning "Configuration de PSReadLine ignorée : $($_.Exception.Message)"
}


# =============================================================================
# 6. Fonctions utilitaires du profil
# =============================================================================

function Get-ShellAdminStatus {
    <#
    .SYNOPSIS
        Indique si le compte Windows est administrateur et si le shell est élevé.
    .DESCRIPTION
        AccountAdmin reste vrai pour un compte administrateur dont le jeton est
        filtré par l'UAC. IsShellElevated décrit le jeton du processus PowerShell.
    .OUTPUTS
        PowerShellProfile.ShellAdminStatus avec deux propriétés booléennes.
    #>
    [CmdletBinding()]
    [OutputType('PowerShellProfile.ShellAdminStatus')]
    param()

    if (-not $IsWindows) {
        throw [PlatformNotSupportedException]::new('Get-ShellAdminStatus est disponible uniquement sous Windows.')
    }

    $statusType = 'PowerShellProfile.ShellAdminStatus' -as [type]
    if (-not $statusType) {
        $adminSource = @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Claims;
using System.Security.Principal;
using Microsoft.Win32.SafeHandles;

namespace PowerShellProfile
{
    public sealed class ShellAdminStatus
    {
        public bool AccountAdmin { get; }
        public bool IsShellElevated { get; }

        private ShellAdminStatus(bool accountAdmin, bool isShellElevated)
        {
            AccountAdmin = accountAdmin;
            IsShellElevated = isShellElevated;
        }

        public static ShellAdminStatus GetCurrent()
        {
            const uint TokenQuery = 0x0008;
            const int TokenElevation = 20;

            if (!OpenProcessToken(GetCurrentProcess(), TokenQuery, out SafeAccessTokenHandle token))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }

            using (token)
            using (var identity = new WindowsIdentity(token.DangerousGetHandle()))
            {
                if (!GetTokenInformation(token, TokenElevation, out uint elevation, sizeof(uint), out _))
                {
                    throw new Win32Exception(Marshal.GetLastWin32Error());
                }

                string adminSid = new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null).Value;
                bool accountAdmin = identity.HasClaim(ClaimTypes.GroupSid, adminSid)
                    || identity.HasClaim(ClaimTypes.DenyOnlySid, adminSid);
                return new ShellAdminStatus(accountAdmin, elevation != 0);
            }
        }

        [DllImport("kernel32.dll", ExactSpelling = true)]
        private static extern IntPtr GetCurrentProcess();

        [DllImport("advapi32.dll", ExactSpelling = true, SetLastError = true)]
        private static extern bool OpenProcessToken(IntPtr process, uint access, out SafeAccessTokenHandle token);

        [DllImport("advapi32.dll", ExactSpelling = true, SetLastError = true)]
        private static extern bool GetTokenInformation(
            SafeAccessTokenHandle token, int informationClass, out uint elevation, uint length, out uint returnedLength);
    }
}
'@
        # Le profil reste autonome. Ne jamais mémoriser les privilèges du processus.
        $dll = "$PSCommandPath.admin.dll"
        if ($PSCommandPath -and [IO.File]::Exists($dll) -and [IO.File]::Exists("$dll.sha256")) {
            try {
                $bytes = [IO.File]::ReadAllBytes($dll)
                $sha256 = [Security.Cryptography.SHA256]
                $sourceHash = [Convert]::ToHexString($sha256::HashData([Text.Encoding]::UTF8.GetBytes($adminSource)))
                $dllHash = [Convert]::ToHexString($sha256::HashData($bytes))
                $expected = "$([System.Environment]::Version.Major) $sourceHash $dllHash"
                if ([IO.File]::ReadAllText("$dll.sha256") -ceq $expected) {
                    # Charger les octets vérifiés sans verrouiller le fichier lors des mises à jour.
                    $assembly = [Reflection.Assembly]::Load($bytes)
                    $statusType = $assembly.GetType('PowerShellProfile.ShellAdminStatus', $true)
                }
            }
            catch {
                $loadError = $_
                Write-Verbose -Message "Compilation en mémoire après échec de chargement : $($loadError.Exception.Message)"
            }
        }
        if (-not $statusType) {
            $statusType = Add-Type -TypeDefinition $adminSource -PassThru -ErrorAction Stop
        }
    }

    $statusType::GetCurrent()
}

& {
    $version = '1.0.1'
    $publishedVersion = Get-Variable -Name PowerShellProfileVersion -Scope 1 -ErrorAction Ignore
    # Une constante laissée par un ancien profil ne peut être remplacée dans cette session.
    if ($null -eq $publishedVersion -or $publishedVersion.Options -eq 'ReadOnly') {
        New-Variable -Name PowerShellProfileVersion -Value $version -Option ReadOnly -Scope 1 -Force
    }
    if (Test-ProfileInsidePsmux) { return }

    Write-Information -MessageData ('{0} v{1}' -f (Split-Path -Leaf $PSCommandPath), $version) `
        -InformationAction Continue

    if ($IsWindows) {
        try {
            $shellAdminStatus = Get-ShellAdminStatus -ErrorAction Stop
            $accountAdmin = $shellAdminStatus.AccountAdmin.ToString().ToLowerInvariant()
            $isShellElevated = $shellAdminStatus.IsShellElevated.ToString().ToLowerInvariant()
            Write-Information -MessageData "AccountAdmin: $accountAdmin" -InformationAction Continue
            Write-Information -MessageData "IsShellElevated: $isShellElevated" -InformationAction Continue
        }
        catch {
            $statusError = $_
            Write-Warning "Statut administrateur du shell indisponible : $($statusError.Exception.Message)"
        }
    }
}

function Open-PowerShellProfile {
    <#
    .SYNOPSIS
        Ouvre le profil PowerShell courant dans l'éditeur disponible.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    param()

    $profilePath = $PROFILE.CurrentUserCurrentHost
    if (-not $PSCmdlet.ShouldProcess($profilePath, 'Créer si absent puis ouvrir dans l''éditeur')) { return }

    if (-not (Test-Path -LiteralPath $profilePath -PathType Leaf)) {
        $null = New-Item -ItemType File -Path $profilePath -Force -Confirm:$false -ErrorAction Stop
    }

    $editorCommand = Get-Command -Name 'code' -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1

    if ($null -ne $editorCommand) {
        & $editorCommand.Source --wait $profilePath
        return
    }

    $notepadCommand = Get-Command -Name 'notepad.exe' -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1

    if ($null -ne $notepadCommand) {
        & $notepadCommand.Source $profilePath
        return
    }

    throw "Aucun éditeur compatible n'a été trouvé pour ouvrir '$profilePath'."
}


function Import-PowerShellProfile {
    <#
    .SYNOPSIS
        Recharge le profil dans la portée appelante, avec dot-sourcing explicite.
    .EXAMPLE
        . Import-PowerShellProfile
    .EXAMPLE
        . $PROFILE.CurrentUserCurrentHost
    .DESCRIPTION
        Le point initial est obligatoire. Un appel ordinaire créerait des
        fonctions temporaires dans la portée de cette fonction. La syntaxe du
        principal et de son local éventuel est vérifiée avant toute exécution.
        Une nouvelle session reste nécessaire pour supprimer d'anciennes
        définitions retirées du fichier ou décharger proprement des modules.
    #>
    [CmdletBinding()]
    param(
        [ValidateNotNullOrEmpty()]
        [string] $Path = $PROFILE.CurrentUserCurrentHost
    )

    if ($MyInvocation.InvocationName -ne '.') {
        throw 'Rechargement refusé sans dot-sourcing. Exécutez : . Import-PowerShellProfile (point suivi d''une espace).'
    }
    Remove-Variable -Name ProfileAllHostsStartup -ErrorAction Ignore
    . (& {
        param($requestedPath)
        $file = Get-Item -LiteralPath $requestedPath -Force -ErrorAction Ignore
        if ($file -isnot [System.IO.FileInfo]) {
            throw "Le profil '$requestedPath' n'existe pas ou ne désigne pas un fichier."
        }
        if (-not (Test-PowerShellProfile -Path $file.FullName -IncludeLocal -ErrorAction Stop)) {
            throw 'Rechargement annulé : syntaxe invalide dans le profil principal ou local.'
        }
        $file.FullName
    } $Path)
}


function Test-PowerShellProfile {
    <#
    .SYNOPSIS
        Vérifie la syntaxe du profil et, sur demande, du fichier local sans les exécuter.
    .DESCRIPTION
        Ce contrôle n'est ni un audit de dépendances ni un test fonctionnel.
        Utiliser Test-ProfileQuality.ps1 du kit fourni pour PSScriptAnalyzer/Pester.
    .PARAMETER IncludeLocal
        Inclut Microsoft.PowerShell_profile.local.ps1 s'il existe à côté du profil.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [ValidateNotNullOrEmpty()]
        [string] $Path = $PROFILE.CurrentUserCurrentHost,
        [switch] $IncludeLocal
    )

    $profileFile = Get-Item -LiteralPath $Path -Force -ErrorAction Ignore
    if ($profileFile -isnot [System.IO.FileInfo]) {
        Write-Error "Le profil '$Path' n'existe pas ou ne désigne pas un fichier."
        return $false
    }

    $files = @($profileFile.FullName)
    if ($IncludeLocal) {
        $localPath = Join-Path -Path (Split-Path -Path $files[0] -Parent) `
            -ChildPath 'Microsoft.PowerShell_profile.local.ps1'
        if ((Test-Path -LiteralPath $localPath -PathType Leaf) -and $localPath -ne $files[0]) {
            $files += $localPath
        }
    }

    $valid = $true
    foreach ($file in $files) {
        $tokens = $null
        $parseErrors = $null
        [void] [System.Management.Automation.Language.Parser]::ParseFile(
            $file, [ref] $tokens, [ref] $parseErrors
        )
        foreach ($parseError in $parseErrors) {
            $valid = $false
            Write-Error ('{0}:{1}:{2}: {3}' -f $file,
                $parseError.Extent.StartLineNumber, $parseError.Extent.StartColumnNumber, $parseError.Message)
        }
    }
    return $valid
}


# =============================================================================
# 7. Modules facultatifs
# =============================================================================

@(
    'posh-git'

    # Attention : Terminal-Icons peut modifier le rendu et les couleurs de
    # Get-ChildItem, y compris celles définies via $PSStyle.FileInfo.
    # 'Terminal-Icons'
) | ForEach-Object {
    if (Get-Module -Name $_) { return }
    # Un dossier (même versionné) ou un fichier candidat suffit pour laisser PowerShell choisir le module.
    if ($_ -eq 'posh-git' -and -not (& {
        foreach ($directory in $env:PSModulePath.Split([IO.Path]::PathSeparator)) {
            if (-not [IO.Path]::IsPathFullyQualified($directory)) { return $true }
            try {
                if ([IO.Directory]::GetFileSystemEntries($directory, 'posh-git*').Length) { return $true }
            }
            catch [IO.DirectoryNotFoundException] { continue }
            catch {
                $lookupError = $_
                Write-Verbose -Message $lookupError.Exception.Message
                return $true
            }
        }
        return $false
    })) { return }
    if (Get-Module -ListAvailable -Name $_) {
        try { Import-Module -Name $_ -Scope Local -ErrorAction Stop }
        catch {
            Write-Warning "Impossible de charger le module facultatif : $($_.Exception.Message)"
        }
    }
}


# =============================================================================
# 8. Sessions psmux
# =============================================================================

function Start-PsmuxWorkspace {
    <#
    .SYNOPSIS
        Initialise le workspace psmux et rejoint la session principale.
    .DESCRIPTION
        Exécute Initialize-PsmuxWorkspace.ps1 à côté du profil. Sans réglages locaux,
        rejoint la session main si elle existe.
    #>
    [System.Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSUseShouldProcessForStateChangingFunctions',
        '',
        Justification = 'Initialisation interactive interne protégée par le garde du profil.'
    )]
    [CmdletBinding()]
    param()

    if ($env:TMUX -or (Test-ProfileInsidePsmux)) {
        return
    }

    $psmuxInit = Join-Path -Path $PSScriptRoot -ChildPath 'Initialize-PsmuxWorkspace.ps1'
    try {
        if (-not (Test-Path -LiteralPath $psmuxInit -PathType Leaf -ErrorAction Stop)) {
            Write-Warning "Le compagnon PSMux est introuvable : '$psmuxInit'."
            return
        }
        & $psmuxInit -Workspace ($PsmuxWorkspace ?? @{}) -ErrorAction Stop
    }
    catch {
        $startupError = $_
        Write-Warning "Impossible de démarrer psmux avec '$psmuxInit' : $($startupError.Exception.Message)"
    }
}


# =============================================================================
# 9. Alias
# =============================================================================

Set-Alias -Name g -Value git
Set-Alias -Name up -Value cd..
Set-Alias -Name cx -Value codex
Set-Alias -Name wg -Value winget
Set-Alias -Name pyt -Value python

function Set-ProjectLocation {
    <#
    .SYNOPSIS
        Rejoint la racine des projets du profil local ou un de ses sous-dossiers directs.
    .PARAMETER Name
        Nom littéral du dossier à ouvrir sous CodexWorkspacePath. Sans nom, ouvre la racine.
    .EXAMPLE
        cdp
    .EXAMPLE
        cdp powershell-profile
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Position = 0)]
        [ValidateNotNullOrEmpty()]
        [string] $Name
    )

    $destination = [string] $PsmuxWorkspace.CodexWorkspacePath
    if (-not [IO.Path]::IsPathFullyQualified($destination)) {
        throw 'Définissez un chemin absolu pour CodexWorkspacePath dans le profil local.'
    }
    if ($PSBoundParameters.ContainsKey('Name')) {
        if ($Name.TrimEnd() -in '', '.', '..' -or $Name -match '[\\/:]') {
            throw 'Indiquez un nom de projet sans chemin, comme dans « cdp powershell-profile ».'
        }
        $destination = [IO.Path]::Combine($destination, $Name)
    }
    if ($PSCmdlet.ShouldProcess($destination, 'Changer de répertoire')) {
        Set-Location -LiteralPath $destination -ErrorAction Stop
    }
}

Set-Alias -Name cdp -Value Set-ProjectLocation

function Set-FavoriteLocation {
    <#
    .SYNOPSIS
        Rejoint un répertoire favori du profil local ou liste les favoris par numéro.
    .PARAMETER Name
        Nom complet du favori, sans distinction de casse, ou numéro unique.
        Sans argument, affiche les favoris sans changer de répertoire.
    .EXAMPLE
        jump
    .EXAMPLE
        jump todo
    .EXAMPLE
        jp 1
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Position = 0)]
        [ValidateNotNullOrEmpty()]
        [string] $Name
    )

    if (-not $FavoriteLocations) {
        throw 'Aucun favori configuré. Définissez $FavoriteLocations dans Microsoft.PowerShell_profile.local.ps1.'
    }

    $byKey = @{}
    foreach ($favorite in $FavoriteLocations) {
        if ($favorite.Id -isnot [int] -or $favorite.Id -lt 1 -or
            $favorite.Alias -isnot [string] -or $favorite.Alias -notmatch '\A[a-z0-9]+\z' -or
            $favorite.Alias -notmatch '[a-z]' -or
            $favorite.Path -isnot [string] -or -not [IO.Path]::IsPathFullyQualified($favorite.Path)) {
            throw 'Configuration des favoris invalide. Vérifiez le numéro, le nom et le chemin absolu.'
        }
        foreach ($key in [string] $favorite.Id, $favorite.Alias) {
            if ($byKey.ContainsKey($key)) {
                throw "Configuration des favoris invalide. Identifiant « $key » en double."
            }
            $byKey[$key] = $favorite
        }
    }

    if (-not $PSBoundParameters.ContainsKey('Name')) {
        $FavoriteLocations | Sort-Object -Property Id
        return
    }
    if (-not $byKey.ContainsKey($Name)) {
        throw "Favori inconnu « $Name ». Exécutez jump ou jp pour afficher les favoris disponibles."
    }

    $destination = $byKey[$Name].Path
    if ($PSCmdlet.ShouldProcess($destination, 'Changer de répertoire')) {
        try {
            Set-Location -LiteralPath $destination -ErrorAction Stop
        }
        catch {
            $locationError = $_
            throw "Favori « $Name » inaccessible ('$destination'). $($locationError.Exception.Message)"
        }
    }
}

Set-Alias -Name jump -Value Set-FavoriteLocation
Set-Alias -Name jp -Value Set-FavoriteLocation

function Backup-File {
    <#
    .SYNOPSIS
        Crée une sauvegarde horodatée à côté du fichier original.
    .DESCRIPTION
        Ajoute la date et l'heure locales au nom complet du fichier. Si la copie
        existe déjà, seul Y majuscule autorise son remplacement.
    .PARAMETER LiteralPath
        Chemin du fichier à copier, sans interprétation des caractères génériques.
    .OUTPUTS
        System.String. Chemin absolu de la copie en cas de succès.
    .EXAMPLE
        bkp ~/.bashrc
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [ValidateNotNullOrEmpty()]
        [string] $LiteralPath
    )

    $source = Get-Item -LiteralPath $LiteralPath -Force -ErrorAction Stop
    if ($source -isnot [IO.FileInfo]) {
        throw "Le chemin doit désigner un fichier : $LiteralPath"
    }

    $timestamp = (Get-Date).ToString('yyyy-MM-dd.HH-mm-ss', [cultureinfo]::InvariantCulture)
    $destination = "$($source.FullName).$timestamp.backup"
    if (-not $PSCmdlet.ShouldProcess($destination, 'Créer une sauvegarde')) { return }

    $overwrite = [IO.File]::Exists($destination)
    if ($overwrite) {
        try {
            $prompt = "Remplacer la sauvegarde « $destination » ? Saisir Y pour confirmer"
            $response = Read-Host -Prompt $prompt -ErrorAction Stop
        }
        catch { return }
        if (-not [string]::Equals($response, 'Y', [StringComparison]::Ordinal)) { return }
    }

    $source.CopyTo($destination, $overwrite).FullName
}

Set-Alias -Name bkp -Value Backup-File

function Invoke-KebCurrentDirectory {
    <#
    .SYNOPSIS
        Renomme récursivement les fichiers et dossiers du répertoire courant avec keb.
    .DESCRIPTION
        Utiliser kb -n pour prévisualiser les changements. Sans argument, kb les
        applique immédiatement, sans confirmation ni possibilité d'annulation.
    .EXAMPLE
        kb -n
    .EXAMPLE
        kb
    #>
    if ($args.Count -eq 0) {
        keb -r -d --ascii .
    }
    elseif ($args.Count -eq 1 -and $args[0] -is [string] -and $args[0] -ceq '-n') {
        keb -n -r -d --ascii .
    }
    else {
        throw 'Utilisation : kb (renommage) ou kb -n (simulation).'
    }
}

Set-Alias -Name kb -Value Invoke-KebCurrentDirectory

function Repair-Keb {
    <#
    .SYNOPSIS
        Répare l'installation npm globale de @frycz/keb lorsque keb.exe est introuvable.
    .EXAMPLE
        fixkb
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param()

    if (-not $PSCmdlet.ShouldProcess('@frycz/keb', "Réparer l'installation npm globale")) { return }

    $npmArguments = @(
        'rebuild', '--global', '@frycz/keb', '--allow-scripts=@frycz/keb',
        '--ignore-scripts=false', '--foreground-scripts'
    )
    $PSNativeCommandUseErrorActionPreference = $false
    $savedPSModulePath = $env:PSModulePath
    try {
        # L'installateur de keb utilise Expand-Archive dans Windows PowerShell avec ses propres modules.
        $env:PSModulePath = $null
        npm @npmArguments
        if ($LASTEXITCODE -ne 0) {
            throw "La réparation npm a échoué : code $LASTEXITCODE."
        }
    }
    finally {
        $env:PSModulePath = $savedPSModulePath
    }
}

Set-Alias -Name fixkb -Value Repair-Keb

function Stop-LocalComputer {
    <#
    .SYNOPSIS
        Demande l’arrêt immédiat du PC local, sans délai ni confirmation par défaut.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param()

    if ($PSCmdlet.ShouldProcess('Ordinateur local', 'Arrêter immédiatement')) {
        shutdown.exe /s /t 0
    }
}

Set-Alias -Name sdw -Value Stop-LocalComputer

function Install-GitAlias {
    <#
    .SYNOPSIS
        Ajoute les alias manquants à la configuration Git globale de l'utilisateur.
    .DESCRIPTION
        À lancer une fois sur demande. Les alias existants sont conservés.
        Les raccourcis s'utilisent avec Git, par exemple git st ou git hist.
    .EXAMPLE
        Install-GitAlias -WhatIf
    .EXAMPLE
        Install-GitAlias
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param()

    $aliases = [ordered]@{
        st      = 'status -sb'
        br      = 'branch'
        sw      = 'switch'
        last    = 'log -1 --stat'
        cm      = 'commit -m'
        unstage = 'restore --staged .'
        amend   = 'commit --amend --no-edit'
        graph   = 'log --graph --decorate --oneline --all'
        lg      = 'log --color --graph --pretty=oneline --abbrev-commit --all'
        hist    = "log --graph --pretty=tformat:'%h%d %s | %an | %ar' --all"
        fp      = 'fetch --prune'
        rb      = 'rebase'
    }

    $git = (Get-Command -Name git -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    # git config --get-all renvoie 1 lorsque la clé est absente.
    $PSNativeCommandUseErrorActionPreference = $false
    foreach ($entry in $aliases.GetEnumerator()) {
        $key = "alias.$($entry.Key)"
        $values = @(& $git config --global --includes --get-all $key)
        if ($LASTEXITCODE -eq 0) {
            if ($values.Count -ne 1 -or $values[0] -cne $entry.Value) {
                Write-Warning "Définition existante de '$key' conservée dans la configuration Git globale."
            }
            continue
        }
        if ($LASTEXITCODE -ne 1) { throw "Échec de lecture de '$key' dans Git (code $LASTEXITCODE)." }

        if ($PSCmdlet.ShouldProcess("Git global : $key", "Ajouter '$($entry.Value)'")) {
            & $git config --global $key $entry.Value
            if ($LASTEXITCODE -ne 0) { throw "Échec d'écriture de '$key' dans Git (code $LASTEXITCODE)." }
        }
    }
}


# =============================================================================
# 10. Configuration locale facultative et navigation
# =============================================================================

function Initialize-ProfileZoxide {
    <#
    .SYNOPSIS
        Active z et zi après la configuration de l'invite, sans remplacer cd.
    #>
    [CmdletBinding()]
    param()

    $application = Get-Command -Name zoxide.exe -CommandType Application -ErrorAction Ignore |
        Select-Object -First 1
    if ($env:POWERSHELL_PROFILE_DEBUG -eq '1') {
        if (-not $application) {
            Write-Information 'zoxide absent. Exécutez Update-ZoxidePrerequisite.' -InformationAction Continue
        }
        if (-not (Get-Command -Name fzf.exe -CommandType Application -ErrorAction Ignore)) {
            Write-Information 'fzf absent pour zi. Exécutez Update-FzfPrerequisite.' -InformationAction Continue
        }
    }
    if (-not $application -or (Get-Variable -Name __zoxide_hooked -ValueOnly -ErrorAction Ignore)) { return }

    # Le script généré rappelle zoxide par son nom et force les deux alias globaux.
    $command = Get-Command -Name zoxide -ListImported -ErrorAction Ignore
    if ($command.CommandType -ne 'Application' -or $command.Source -ne $application.Source) {
        Write-Warning 'Initialisation de zoxide ignorée : la commande zoxide masque zoxide.exe.'
        return
    }
    # Une seule énumération évite deux recherches infructueuses dans tout le PATH.
    foreach ($candidate in Get-Command -Name 'z*' -ListImported -ErrorAction Ignore) {
        $name = $candidate.Name
        if ($candidate.CommandType -in 'Application', 'ExternalScript') {
            $name = [IO.Path]::GetFileNameWithoutExtension($name)
        }
        if ($name -in 'z', 'zi') {
            Write-Warning "Initialisation de zoxide ignorée : la commande '$name' existe déjà."
            return
        }
    }

    $previousExitCode = Get-Variable -Name LASTEXITCODE -Scope Global -ValueOnly -ErrorAction Ignore
    try {
        $PSNativeCommandUseErrorActionPreference = $false
        $initialization = & $application.Source init powershell 2>$null | Out-String
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($initialization)) {
            Write-Warning "Initialisation de zoxide impossible (code $LASTEXITCODE). Vérifiez zoxide init powershell."
            return
        }
        . ([scriptblock]::Create($initialization))
    }
    catch {
        $initializationError = $_
        Write-Warning "Initialisation de zoxide impossible ($($initializationError.Exception.GetType().Name))."
    }
    finally {
        if ($null -eq $previousExitCode) {
            Remove-Variable -Name LASTEXITCODE -Scope Global -ErrorAction Ignore
        }
        else { Set-Variable -Name LASTEXITCODE -Scope Global -Value $previousExitCode }
    }
}


# Ce fichier permet de séparer les réglages propres à une machine du profil
# principal. Il peut être exclu d'un dépôt Git.
$PsmuxWorkspace = $null
$FavoriteLocations = $null
if (Test-Path -LiteralPath "$PSScriptRoot/Microsoft.PowerShell_profile.local.ps1" -PathType Leaf) {
    try {
        . "$PSScriptRoot/Microsoft.PowerShell_profile.local.ps1"
    }
    catch {
        Write-Warning (
            "Impossible de charger le profil local '$PSScriptRoot/Microsoft.PowerShell_profile.local.ps1' : " +
            $_.Exception.Message
        )
    }
}

Initialize-ProfileZoxide

# =============================================================================
# 11. Diagnostic du temps de chargement
# =============================================================================

# Mesure uniquement ce fichier (local compris), pas le démarrage complet du terminal.
$PSBoundParameters['ProfileLoadTimer'].Stop()

if ($env:POWERSHELL_PROFILE_DEBUG -eq '1') {
    Write-Information -MessageData (
        'Profil PowerShell chargé en {0:N0} ms.' -f
        $PSBoundParameters['ProfileLoadTimer'].Elapsed.TotalMilliseconds
    ) -InformationAction Continue
}

# Démarrer automatiquement le workspace psmux uniquement depuis
# un shell interactif extérieur à psmux.
if (-not $env:TMUX -and -not (Test-ProfileInsidePsmux)) {
    if (Test-Path -LiteralPath 'Function:\Start-PsmuxWorkspace') {
        Start-PsmuxWorkspace
    }
    else {
        Write-Error -Message 'La fonction Start-PsmuxWorkspace est introuvable dans le profil.' -ErrorAction Continue
    }
}
