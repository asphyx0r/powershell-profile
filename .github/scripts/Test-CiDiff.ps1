#requires -Version 7.4
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$base = $env:BASE_SHA
$range = $env:TIP_SHA
if ($base -and $base -notmatch '^0+$') {
    $range = "$base..$range"
}
else {
    $base = @() | git mktree
    if ($LASTEXITCODE -ne 0) { throw 'Cannot create the empty base tree.' }
}
$messages = Join-Path $env:RUNNER_TEMP 'commit-message.txt'
$commits = @(git rev-list --no-merges $range)
if ($LASTEXITCODE -ne 0) { throw 'Cannot enumerate source commits.' }
foreach ($commit in $commits) {
    $message = git show -s --format=%B $commit
    if ($LASTEXITCODE -ne 0) { throw "Cannot read commit $commit." }
    Set-Content -LiteralPath $messages -Value $message -Encoding utf8NoBOM
    & ./.githooks/Test-CommitMessage.ps1 -MessageFile $messages
}
$reports = Join-Path $env:RUNNER_TEMP 'profile-reports'
$hookVersion = & pwsh -NoProfile -Command '$PSVersionTable.PSVersion.ToString()'
if ($LASTEXITCODE -ne 0) { throw 'Cannot identify the hook runtime.' }
Set-Content -LiteralPath (Join-Path $reports 'hook-runtime.txt') -Value $hookVersion
bash .githooks/pre-commit $base
exit $LASTEXITCODE
