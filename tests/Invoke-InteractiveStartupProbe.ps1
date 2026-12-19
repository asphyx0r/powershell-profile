[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $Path,

    [Parameter(Mandatory)]
    [string] $GuardName
)

# Dans ce processus de test, les deux types simulent uniquement les entrées de la garde.
class Console {
    static [bool] $IsInputRedirected
    static [bool] $IsOutputRedirected
}

class Environment {
    static [bool] $UserInteractive = $true
    static [string[]] $Arguments

    static [string[]] GetCommandLineArgs() { return [Environment]::Arguments }
}

function Test-ObservedInteractiveSession {
    $guardFunction = Get-Item -LiteralPath "Function:$GuardName" -ErrorAction Stop
    $observation.Decision = & $guardFunction
    $observation.Decision
}

function Invoke-StartupProbe { $observation.Started = $true }
function Invoke-NavigationProbe { $observation.Navigation = $true }
function Invoke-EmptyFixture { }

$ErrorActionPreference = 'Stop'
$env:TMUX = $null
$env:PSMUX_SESSION = $null
$env:PSMUX_ACTIVE = $null
Set-Alias -Name $GuardName -Value Test-ObservedInteractiveSession
Set-Alias -Name Start-PsmuxWorkspace -Value Invoke-StartupProbe
Set-Alias -Name Invoke-PsmuxInitialization -Value Invoke-StartupProbe
Set-Alias -Name Initialize-ProfileEncoding -Value Invoke-EmptyFixture
Set-Alias -Name Initialize-ProfileZoxide -Value Invoke-NavigationProbe
Set-Alias -Name Get-Module -Value Invoke-EmptyFixture

foreach ($case in @(
        @{ Name = 'désactivation explicite'; Skip = '1' }
        @{ Name = 'entrée redirigée'; RedirectInput = $true }
        @{ Name = 'sortie redirigée'; RedirectOutput = $true }
        @{ Name = 'processus non interactif'; Args = @('-NonInteractive') }
        @{ Name = 'commande'; Args = @('-Command', 'Get-Date') }
        @{ Name = 'commande encodée'; Args = @('-ec', 'QQ==') }
        @{ Name = 'fichier'; Args = @('-File', 'demo.ps1') }
        @{ Name = 'fichier positionnel'; Args = @('demo.ps1') }
        @{ Name = 'console interactive'; Expected = $true }
        @{ Name = 'console après commande'; Args = @('-NoExit', '-Command', 'Get-Date'); Expected = $true }
    )) {
    $env:POWERSHELL_PROFILE_SKIP_INTERACTIVE = $case.Skip
    [Console]::IsInputRedirected = [bool] $case.RedirectInput
    [Console]::IsOutputRedirected = [bool] $case.RedirectOutput
    [Environment]::Arguments = @(
        'pwsh'
        if ($case.Args) { $case.Args }
    )
    $observation = @{ Decision = $null; Started = $false; Navigation = $false }
    & $Path 6>$null
    $expected = [bool] $case.Expected
    if ($GuardName -eq 'Test-ProfileInteractiveSession' -and $observation.Navigation -ne $expected) {
        throw "Initialisation zoxide inattendue pour le cas '$($case.Name)' (attendu $expected)."
    }
    if ($observation.Decision -ne $expected -or $observation.Started -ne $expected) {
        throw ("{0} ({1}) : attendu={2}, décision={3}, démarrage={4}." -f
            $GuardName, $case.Name, $expected, $observation.Decision, $observation.Started)
    }
}
