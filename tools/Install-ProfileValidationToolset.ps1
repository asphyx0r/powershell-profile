#requires -Version 7.2.11
<#
.SYNOPSIS
    Installe explicitement les versions de référence de Pester et PSScriptAnalyzer.
.DESCRIPTION
    Ne modifie aucun profil ni paramètre de confiance PSGallery. N'élève pas les
    privilèges. Ne désinstalle aucune autre version. -WhatIf ne fait aucune requête
    réseau ni installation. Les confirmations de PSGallery restent éventuelles.
.EXAMPLE
    pwsh -NoProfile -File .\Install-ProfileValidationToolset.ps1 -WhatIf
.EXAMPLE
    pwsh -NoProfile -File .\Install-ProfileValidationToolset.ps1
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param()

$ErrorActionPreference = 'Stop'
$dependencies = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'ProfileValidationModuleVersions.psd1')

foreach ($name in @('PSScriptAnalyzer', 'Pester')) {
    $version = [version] $dependencies[$name]
    $installed = Get-Module -ListAvailable -Name $name |
        Where-Object Version -EQ $version |
        Select-Object -First 1
    if ($null -ne $installed) {
        Write-Output "$name $version est déjà disponible."
        continue
    }
    if ($PSCmdlet.ShouldProcess("$name $version, portée CurrentUser", 'Télécharger depuis PSGallery et installer')) {
        # Aucun -Force, -AllowClobber, changement de politique d'exécution ou de dépôt.
        Install-Module -Name $name -RequiredVersion $version -Repository PSGallery `
            -Scope CurrentUser -ErrorAction Stop
        $verified = Get-Module -ListAvailable -Name $name | Where-Object Version -EQ $version
        if ($null -eq $verified) { throw "$name $version reste introuvable après l'installation." }
        Write-Output "$name $version installé pour l'utilisateur courant."
    }
}
