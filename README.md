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
an installer prompt, enter uppercase `Y`. With identical copies in both
scopes, startup loads local settings and attaches the workspace once.
Dot-source `Import-PowerShellProfile` to reload explicitly.

`--force` skips all interactive confirmations. The installer's exact caution is
`skip user validation (CAUTION: script will overwrite existing files)`.

The installer deploys the profile, `Initialize-PsmuxWorkspace.ps1` and
`Microsoft.PowerShell_profile.local.ps1` in the same directory. If the
installed local settings differ, it asks before replacing them and backs
up the previous file beside the new one. With `--force`, it makes the same
backup and replaces the file without prompting. It keeps identical settings
in place. With `--profile`, it looks for local settings beside the selected
source profile and installs them if present.

On Windows, the installer compiles the repository profile's administrator
check once per target. It places `.admin.dll` and `.admin.dll.sha256` beside
the profile, appending both suffixes to its full filename. These files
follow the same preview, confirmation, backup and rollback rules as the
other companions. Run the installer with the PowerShell executable used by
your initial terminal. A shell using another .NET major version compiles
the check in memory on its first call in that process. Custom profiles
and sources with an Internet zone mark skip precompilation.

On one computer, installations targeting the same profile
directory run one at a time. When `Current` and `All` share that directory,
installing the second scope keeps an identical companion in place. If it needs to
change, the installer warns that the replacement affects both scopes and
asks for confirmation. Use `--dry-run` to preview the impact or `--force`
to approve the replacement without a prompt. The installer saves the
previous companion alongside the replacement. A second installer reports
lock contention and stops after 30 seconds if the directory is still busy.

On Windows, installation preserves the Internet zone mark on downloaded
scripts, including with `--force`. After reviewing the source, you can
unblock each installed file manually with `Unblock-File -LiteralPath`.
If recovery encounters a concurrent edit, the installer reports the paths
of the files available for manual recovery.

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

### Interactive shortcuts

| Shortcut | Command | Example |
| --- | --- | --- |
| `g` | `git` | `g status -sb` |
| `up` | `cd..` | `up` moves to the parent directory. |
| `sdw` | `shutdown /s /t 0` | `sdw -WhatIf` previews **immediate shutdown**. |
| `cx` | `codex` | `cx --version` |
| `wg` | `winget` | `wg list` |
| `pyt` | `python` | `pyt --version` |
| `cdp` | `Set-ProjectLocation` | `cdp powershell-profile` |
| `jump`, `jp` | `Set-FavoriteLocation` | `jump todo`, `jp 1` |
| `z` | Jump to a known directory with zoxide | `z powershell` |
| `zi` | Choose a known directory with fzf | `zi` |

The external commands must be available on your `PATH`. The `g` alias uses
your existing Git configuration. For example, `g st` runs `git status -sb`
if you have configured the `st` alias provided by `Install-GitAlias`.

### Go to a favorite directory with jump or jp

Run `jump` or `jp` without arguments to list favorites by number without
changing directories. With the supplied settings, `jump todo` and `jp 1`
both open the TODO directory. Use `jp 5 -WhatIf` to preview a move.

Edit `$FavoriteLocations` in `Microsoft.PowerShell_profile.local.ps1`
beside the profile. Each entry has a unique positive integer `Id`, a unique
`Alias` made of letters and digits with at least one letter, and an absolute
directory `Path`. Names are case-insensitive and must match in full.
Reordering entries keeps their numbers intact.

Only the selected directory needs to be accessible. An unknown name or
number, an invalid configuration or an inaccessible destination raises an
error and leaves the current directory unchanged. No directory is created.

### Change projects with cdp

From any directory, run `cdp` to go to the root configured by
`$PsmuxWorkspace.CodexWorkspacePath` in the
[local settings](#optional-psmux-workspace). PSMux does not need to be running.
Pass one direct subdirectory name to go there instead. This example assumes
that `C:\Example\Workspaces` is the root and contains `powershell-profile`.

```powershell
cdp powershell-profile
cdp
```

The first command opens `C:\Example\Workspaces\powershell-profile`.
The second returns to `C:\Example\Workspaces`. Quote names with spaces.
Brackets are treated literally. Any existing direct subdirectory works,
including one without a Git repository.

An unconfigured or missing root, an unknown directory, a file, or a path
such as `..` or `parent\child` raises an error and leaves the current
directory unchanged. The command never creates directories.

### Find visited directories with zoxide

The interactive profile loads [zoxide](https://github.com/ajeetdsouza/zoxide)
when `zoxide.exe` is on your `PATH`. This includes new PowerShell panes in
PSMux. The profile keeps `cd` bound to `Set-Location`. Changes made with
`cd`, `up` and `cdp` are learned when the prompt returns.

Using the project from the previous example, run each command separately.

```powershell
cdp powershell-profile
up
z powershell
zi
```

If that project is the only matching entry, `z powershell` returns to it.
`zi` opens a picker. Press Enter to select a directory or Esc to cancel.
The picker requires [fzf](https://github.com/junegunn/fzf) 0.51.0 or later.
Without fzf, `z` still works.

The profile never installs either tool at startup. To preview maintenance
in PowerShell 7.6 on Windows, run the commands below. Omit `-WhatIf` on
the command for the tool you need and review the confirmation. Each
command prepares the WinGet module and repairs WinGet before installing
or updating its own package.

```powershell
Update-ZoxidePrerequisite -WhatIf
Update-FzfPrerequisite -WhatIf
```

Open a new console and check `Get-Command zoxide, fzf, z, zi`. An existing
PSMux server may still have the old `PATH`. Missing tools are silent at
startup. Set `$env:POWERSHELL_PROFILE_DEBUG = '1'` before loading the
profile for diagnostics. A conflicting command or failed initialization
produces a warning and lets startup continue.

`Update-PowerShellPrerequisites` also covers both packages. Run it outside
PSMux. It also maintains PowerShell, fastfetch and PSMux, may stop PSMux
sessions with consent, and does not undo earlier updates on failure.

Zoxide stores visited paths locally. Before using
[zoxide 0.11.0](https://github.com/ajeetdsouza/zoxide/releases/tag/v0.11.0),
back up any old `db.zo` in the zoxide data directory. Migration writes
plain text to `db.txt` and removes the old file. To revert the profile,
open `pwsh -NoProfile` and restore the installer backups for the files
it replaced. This leaves installed packages and navigation data in place.

### Back up a file with bkp

Use `bkp` (an alias for `Backup-File`) with a single file path. Quote paths
that contain spaces. The command treats brackets and other wildcard
characters literally.

```powershell
bkp ~/.bashrc
```

For example, at 11:58:01 local time on November 6, 2026, this creates
`~/.bashrc.2026-11-06.11-58-01.backup` beside the original and returns the
absolute path of the copy as a string. The original stays unchanged.

If the backup already exists, enter uppercase `Y` to replace it. Any other
response, including `y` or Enter, keeps the existing backup and returns no path.

### Rename files and directories with kb

The `kb` alias requires `keb` on your `PATH`. Check the current directory and
preview the changes first.

```powershell
Get-Location
kb -n
```

`kb -n` runs `keb -n -r -d --ascii .` without changing any names.
**Running `kb` immediately renames files and directories recursively** using
`keb -r -d --ascii .`. It converts names to ASCII kebab case without prompting
and has no built-in undo. Each call uses the current directory. The alias
rejects all other arguments before starting `keb`.

### Repair keb with fixkb

If `keb` reports `ENOENT` for `keb.exe` after an update, run `fixkb` (an alias
for `Repair-Keb`). It requires npm on your `PATH` and a global installation
of `@frycz/keb`.

```powershell
fixkb
```

This runs the package's npm rebuild scripts, which can download the missing
executable. It restores `PSModulePath` even if npm fails and reports any
nonzero exit code. Use `fixkb -WhatIf` to preview the repair without running
npm. Neither command renames files.

### Optional PSMux workspace

To customize the workspace, edit `Microsoft.PowerShell_profile.local.ps1`
beside the installed profile. Set the three paths to existing folders on
your machine.

```powershell
$PsmuxWorkspace = @{
    MainToolsPath = 'C:\Example\Tools'
    CodexWorkspacePath = 'C:\Example\Workspaces'
    GDrivePath = 'C:\Example\Drive'
}
```

Opening an interactive console outside PSMux calls `Start-PsmuxWorkspace`.
You can also run this function manually. It executes the companion once.
With the required paths configured, the companion creates missing `main`
and `codex` sessions and attaches to `main`. It resolves the `codex`
executable when creating the session or resuming Codex.

The initial PowerShell console displays the profile version and Windows
administrator status before starting PSMux. New PowerShell panes keep the
profile's functions, UTF-8 encoding, colors and PSReadLine settings. They
skip the banner and the automatic administrator check. Use
`$PowerShellProfileVersion` and `Get-ShellAdminStatus` to check them on demand.

Each status check reads the current process token. `AccountAdmin` includes
administrators running with a filtered token. `IsShellElevated` reports
whether the shell itself is elevated. Before loading the DLL, the profile
checks the .NET major version and the SHA-256 hashes of the C# source and
the binary. If a file is missing, incompatible or unreadable, it compiles
the same source in memory. Reinstall the profile to rebuild the DLL.

The profile checks the module search paths for a `posh-git` candidate
before asking PowerShell to discover and import it. Installing the module
later takes effect on the next startup or explicit reload. The PSMux
companion resolves the executable once per workspace launch.

Without local workspace settings, startup uses the existing sessions.

| Existing sessions | Startup behavior |
| --- | --- |
| Both `main` and `codex` | Attach to `main`. |
| Only `main` | Warn that `codex` is missing and attach to `main`. |
| Only `codex` or neither session | Warn and return to the PowerShell prompt. |

This warning names the local settings file needed to create `main`.

If the startup function is missing, the profile reports an error. If
`Initialize-PsmuxWorkspace.ps1` is missing or unreadable, or `psmux` is
unavailable, a warning explains the cause and the PowerShell prompt remains
available.

Capture of the Codex pane is disabled by default. To record a new or
resumed Codex session, add these settings after the workspace
definition. Choose an existing directory on a local Windows volume that
supports access control.

```powershell
$PsmuxWorkspace.EnableCodexCapture = $true
$PsmuxWorkspace.LogDirectory = $env:TEMP
```

The collector stores raw terminal output, which may contain private content,
in the user-only `psmux-codex-capture` subdirectory. Read
`codex-capture.previous.log` followed by `codex-capture.log` for the latest
output. Each file holds at most 5 MiB (5,242,880 bytes). Rotation happens
while the session runs. Existing `codex.log` files are outside this rotation.

Install the included [.psmux.conf](.psmux.conf) separately as
`$HOME/.psmux.conf`. If you already have that file, review and merge the
settings. The configuration expects the external PPM plugin manager at
`~/.psmux/plugins/ppm/plugin.conf` and lists the continuum, logging and
resurrect plugins.

### Restore PSMux after a restart

The repository's local settings enable both options below. If you maintain
your own local settings, add them after the workspace definition. Each
option defaults to `$false` when omitted.

```powershell
$PsmuxWorkspace.EnableSessionRestore = $true
$PsmuxWorkspace.EnableCodexResume = $true
```

Keep Continuum's periodic saves enabled (15 minutes by default). Leave
`@continuum-restore`, `@continuum-boot` and `@resurrect-overwrite` off.
To save immediately before restarting, press `Ctrl+B` then `Ctrl+S` with
the default bindings.

On the first interactive launch outside PSMux, the profile checks for
**any** running session. If none exists, it uses the installed
`psmux-resurrect/scripts/restore.ps1` plugin to restore all sessions from
the version 2 snapshot referenced by `$HOME/.psmux/resurrect/last`.
This also applies after you close every session manually. Use only trusted
plugins and snapshots. Resurrect can restart programs from its process list.

Startup checks the restored windows and panes, creates only missing
`main` and `codex` sessions and attaches to `main`. It preserves the active
window in an existing or restored `main`. A newly created `main` opens on
`git`. When the window size is unchanged, the profile corrects a one-row
shift observed with PSMux 3.4.0 in two vertically stacked panes.

If the plugin or snapshot is missing or invalid, startup falls back to
normal creation with the configured directories. Make sure mapped drives
are available before opening PowerShell. A missing pane directory prevents
automatic restoration. After a partial restore, inspect any warnings.
Existing sessions are never rebuilt to repair a missing pane.

With both options enabled, the profile resumes Codex in the unique pane
titled `agent: codex` in the restored `codex:agent` window. The snapshot
must identify the foreground program as `codex` or `node_repl` (with or
without `.exe`). For `node_repl`, a valid Codex session ID for the saved
directory is also required. Without it, the pane stays idle.

The restored session must be unattached with an idle PowerShell prompt
in the saved directory. If a check fails, the profile leaves the pane
alone. A newly created session still starts `codex` normally. Setting
`EnableCodexResume` to `$false` leaves the restored shell alone.

### Resume the Codex conversation by ID

The optional [SessionStart hook](tools/psmux-codex-hooks.json) associates
the agent pane with its conversation. The profile installer leaves Codex
configuration untouched.

1. Install the profile and companion together. The hook locates
   `Initialize-PsmuxWorkspace.ps1` beside the PowerShell 7 console profile.
2. Merge the template's `SessionStart` entry into `$CODEX_HOME/hooks.json`
   (default `$HOME/.codex/hooks.json`). Preserve other hooks and avoid
   duplicate registrations. If you already use inline hooks in
   `config.toml`, use the corresponding
   [Codex hook configuration](https://developers.openai.com/codex/hooks/).
3. Review the command in `/hooks` and trust it in Codex CLI. Start or
   resume a conversation in the agent pane after approval. An already
   running conversation is not recorded retroactively.

The hook checks the PSMux session, pane ID, title, foreground program
and working directory. When PSMux reports `pwsh`, `psmux` or `node_repl`,
the hook also verifies that Codex started it in that pane.
It replaces `$HOME/.psmux/codex-session.json`
atomically with the UUID, directory and UTC update time. It does not
store conversation text or require terminal capture.

With a matching record, the companion runs `codex resume <UUID>` inside
the restored pane. If the record is missing, invalid or for a different
directory, only a snapshot that identifies `codex` directly opens the
`codex resume` picker. A failed lookup (CLI exit code 1) also opens the
picker once. The profile never selects a conversation by recency.

To stop recording, disable the hook in `/hooks`. If you remove the hook,
also remove the saved association to avoid resuming an old conversation
in the same directory.

### Runtime dependency references

The Windows verification used PSMux 3.4.0 (build `20aa1d7`). The WinGet
version probe reported `v1.30.320`. The available commands for querying
packages and repairing WinGet came from `Microsoft.WinGet.Client` 1.29.380.
To compare the tools on another machine:

```powershell
psmux --version
winget --version
Get-Command Get-WinGetPackage, Find-WinGetPackage, Repair-WinGetPackageManager |
    Select-Object Name, Source, Version
```

During maintenance the profile reuses a compatible installed
`Microsoft.WinGet.Client` from PSGallery after checking the module identity,
exported cmdlets and parameters. If necessary it installs the qualified
1.29.380 version. Use PowerShell 7.6 LTS for WinGet maintenance.
`Update-WinGetPrerequisite -WhatIf` works offline.

The installed PPM, continuum, logging and resurrect plugin files matched
revision `0805ad25410d5d82be779bee6f95be7dd2fcfd77` of the
[PSMux plugins repository](https://github.com/psmux/psmux-plugins/tree/0805ad25410d5d82be779bee6f95be7dd2fcfd77),
allowing for Windows line endings. PPM installs copies of the plugin
directories. For each update, prepare the four proposed plugin copies in a
staging directory and select the full upstream commit you have reviewed.
Use a local clone of the upstream repository as the reference. The checker
exports the selected commit and accepts CRLF differences in text files.

```powershell
git clone https://github.com/psmux/psmux-plugins.git plugin-reference
$check = @{
    ReferenceRepository = './plugin-reference'
    Revision = '0805ad25410d5d82be779bee6f95be7dd2fcfd77'
}
./tools/Test-PsmuxPlugins.ps1 @check -PluginRoot ./staged-plugins
./tools/Test-PsmuxPlugins.ps1 @check -PluginRoot (Join-Path $HOME '.psmux/plugins')
```

Stop the update if any comparison fails. After all four pass, install
the verified copies, repeat the comparison against the installed path
and record the reviewed revision here.

## Validation

The compatibility floor is PowerShell 7.2.11. Use the maintained 7.6 LTS
line for daily use. Install the pinned
Pester and PSScriptAnalyzer versions when you first set up the development
environment, then run the checks from the repository root.

```powershell
pwsh -NoProfile -File ./tools/Install-ProfileValidationToolset.ps1
pwsh -NoProfile -NonInteractive -File ./tools/Test-ProfileQuality.ps1
```

The checks inventory tracked PowerShell files in a Git checkout, parse them,
run PSScriptAnalyzer on production files and execute the Pester suites in
`tests/`. Exported kits use the root, `tools/` and `tests/` directories.
They write reports to `tools/reports/` by default. Verify the Windows
status from each of the three account or token contexts
with the same checkout. The probe prints the commit and the observed values.

```powershell
pwsh -NoProfile -File ./tests/Test-WindowsAdminContext.ps1 -Context Standard
pwsh -NoProfile -File ./tests/Test-WindowsAdminContext.ps1 -Context FilteredAdmin
pwsh -NoProfile -File ./tests/Test-WindowsAdminContext.ps1 -Context ElevatedAdmin
```

The default probe requires the profile to match `HEAD`. To test an isolated
installation, supply `-InstalledProfile` with its absolute path. The probe
requires an exact match with the working copy and reports the file hash
and compilation count. Two calls in a fresh process should produce zero
compilations with a matching DLL and one with the in-memory fallback.

The Windows CI tests PowerShell 7.2.11, 7.6.11 LTS and 7.7.1 in parallel.
A separate job scans the history reachable from the checked-out commit with
Betterleaks 1.10.1, then checks the diff, commit messages and Git hooks.
Detected secrets and scanner errors fail the required **Profile quality** check.
Each job checks package hashes on cache hits and misses before extraction.
PSScriptAnalyzer 1.24.0 requires .NET 8 or later. When testing 7.2.11,
pass `-AnalyzerPowerShellPath` with the full path of a PowerShell 7.4+
executable. Parsing and Pester still run under 7.2.11. The quality summary
records both engine versions. A successful CI run retains the tested commit,
the summary and the NUnit results for each engine. If validation stops
before Pester runs, the artifact contains a failure notice and the reports
produced so far.

After the first successful workflow run, select **Profile quality** as a
required check for `main`. Verify on a pull request that a failing check
blocks merging and that a corrected revision clears the block.

### Git hooks

On Windows, put PowerShell 7.4 or later on `PATH` as `pwsh` for the pinned
PSScriptAnalyzer module. Install the validation modules as described above.
Enable the hooks in each development clone with Git for Windows.

```powershell
git config --local core.hooksPath .githooks
```

Install [Betterleaks 1.10.1](https://github.com/betterleaks/betterleaks/releases/tag/v1.10.1)
on `PATH` and check its version with `betterleaks version`. The pre-commit
hook scans all staged additions, including Markdown and configuration, with
the default rules enabled by [.betterleaks.toml](.betterleaks.toml).
Findings block the commit. If the pinned scanner is unavailable or errors,
the hook tries Gitleaks. Review the staged content manually when Gitleaks
uses its default rules or neither scanner completes, as described in
[COMMIT_RULES.md](COMMIT_RULES.md).

Before a commit, Git checks staged PowerShell changes for trailing whitespace,
trailing blank lines, tabs in indentation and spacing around operators and
pipes. The hook parses each changed script and runs PSScriptAnalyzer against
its indexed contents. The commit message hook checks the Conventional
Commit header, line lengths and trailer
syntax specified in [COMMIT_RULES.md](COMMIT_RULES.md). Review the English
wording, scope and accuracy of the description before committing.

Before a push, each distinct destination branch revision runs the Pester tests tagged
`PrePush` in a temporary directory. They include the shell administrator and
PSMux capture type contracts. A failing check stops the commit or push.

### Script naming exceptions

Scripts that perform a main action use `Verb-Noun.ps1` with an approved verb
and a precise singular noun in PascalCase.

- **PowerShell profiles.** The versioned `Microsoft.PowerShell_profile.ps1`,
  profile filenames resolved through `$PROFILE`, and the optional
  `Microsoft.PowerShell_profile.local.ps1` keep their established names. Test
  fixtures that reproduce these installed profiles use the same names.
- **Pester suites.** Use `Verb-Noun.Tests.ps1`. The `Verb-Noun` base follows
  the script naming convention, and `.Tests.ps1` supports Pester discovery.
- **Legacy PSMux companion.** For custom `--profile` packages, the installer
  first looks for `Initialize-PsmuxWorkspace.ps1` beside the profile. It also
  supports packages that supply only `psmux-init.ps1`, installing that file
  as `Psmux-Init.ps1` on Windows and `psmux-init.ps1` on other platforms.

## Releases and support

Repository tags identify the whole project. The profile, the PSMux
companion and the installer report their own versions. See the
[change history](CHANGELOG.md) for the commits in each release.

Report problems in the [issue tracker](https://github.com/asphyx0r/powershell-profile/issues).
Remove personal paths, conversation IDs and terminal output before posting.
This repository does not specify a license.
