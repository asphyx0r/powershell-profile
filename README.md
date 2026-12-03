# PowerShell Profile

This project versions a beta profile for interactive PowerShell 7 on Windows.
It configures encoding, colors and PSReadLine, provides on-demand maintenance
commands, and can start an optional PSMux workspace.

## Installation

Run these commands from the repository root in PowerShell 7. The first command
shows the selected profile, installation target and planned backups. Once you
have reviewed the plan, run the second command to install.

```powershell
pwsh -NoProfile -File ./tools/Install-Profile.ps1 --target Current --dry-run
pwsh -NoProfile -File ./tools/Install-Profile.ps1 --target Current
```

`Current` targets the current user's profile for the console host.
`--target All` selects the current user's profile for all hosts. To approve
an installer prompt, enter uppercase `Y`.

`--force` skips all interactive confirmations. The installer's exact caution is
`skip user validation (CAUTION: script will overwrite existing files)`.

The installer deploys the profile and its `Psmux-Init.ps1` companion.

## Usage

Open a new interactive PowerShell 7 console to load the profile. In an
interactive console that has already loaded it, dot-source the reload function.

```powershell
. Import-PowerShellProfile
```

For an installation made with `--target All`, reload that profile explicitly.

```powershell
. Import-PowerShellProfile -Path $PROFILE.CurrentUserAllHosts
```

Use `pwsh -NoProfile` for automation.

### Optional PSMux workspace

Put machine-specific settings in `Microsoft.PowerShell_profile.local.ps1` next
to the installed profile. Replace the three example paths with existing folders
on your machine.

```powershell
$PsmuxWorkspace = @{
    MainToolsPath = 'C:\Example\Tools'
    CodexWorkspacePath = 'C:\Example\Workspaces'
    GDrivePath = 'C:\Example\Drive'
}
```

With the workspace configured and `psmux` and `codex` on `PATH`, the profile can
start the workspace when you open an interactive console outside PSMux. If
startup fails, the PowerShell prompt remains available. The Codex pane appends
terminal output, which may contain private content, to `$env:TEMP/codex.log`
by default.

Install the included [.psmux.conf](.psmux.conf) separately as
`$HOME/.psmux.conf`. If you already have that file, review and merge the
settings. The configuration expects the external PPM plugin manager at
`~/.psmux/plugins/ppm/plugin.conf` and lists the continuum, logging and
resurrect plugins.

## Validation

The quality checks require PowerShell 7.2.11 or later. Install the pinned
Pester and PSScriptAnalyzer versions when you first set up the development
environment, then run the checks from the repository root.

```powershell
pwsh -NoProfile -File ./tools/Install-ProfileValidationTools.ps1
pwsh -NoProfile -NonInteractive -File ./tools/Test-ProfileQuality.ps1
```

The checks parse scripts, run PSScriptAnalyzer and execute the Pester tests.
They write reports to `tools/reports/` by default. Validate the live Windows
and PSMux behavior separately.
