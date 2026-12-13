#requires -Version 7.2.11
[CmdletBinding()]
param([Parameter(Mandatory)] [string] $MessageFile)

$ErrorActionPreference = 'Stop'
$lines = [IO.File]::ReadAllLines((Resolve-Path -LiteralPath $MessageFile).ProviderPath)
if ($lines.Count -eq 0) { throw 'A commit subject is required.' }
$subject = $lines[0]
$types = 'build|chore|ci|docs|feat|fix|perf|refactor|revert|style|test'
$header = "^($types)\([a-z0-9][a-z0-9._/-]*\)!?: [a-z]\S*(?: \S+)*$"
if ($subject -cnotmatch $header -or $subject.EndsWith('.')) {
    throw 'Use type(scope): lowercase description, with an optional ! before the colon and no final period.'
}
if ($subject.Length -gt 50) { throw 'The commit subject exceeds 50 characters.' }
if ($lines.Count -gt 1 -and $lines[1] -ne '') { throw 'Separate the subject and body with a blank line.' }

for ($lineNumber = 2; $lineNumber -lt $lines.Count; $lineNumber++) {
    $line = $lines[$lineNumber]
    if ($line.Length -gt 72 -or $line -cne $line.Trim()) {
        throw "Line $($lineNumber + 1) must fit 72 characters and have no surrounding whitespace."
    }
}

$last = $lines.Count - 1
while ($last -ge 2 -and $lines[$last] -eq '') { $last-- }
if ($last -lt 2) { return }
$first = $last
while ($first -gt 2 -and $lines[$first - 1] -ne '') { $first-- }
$trailer = '^([\w-]+|breaking change)(: |:$| #)(.*)$'
if ($lines[$first] -notmatch $trailer) {
    $metadata = '^(Refs|BREAKING[ -]CHANGE|Signed-off-by|Co-authored-by|Reviewed-by|Acked-by|Tested-by)(:| #)'
    if ($lines[$first..$last] -match $metadata) {
        throw 'Separate the body and footers with a blank line.'
    }
    return
}

# The final metadata paragraph can include wrapped trailer values.
for ($lineNumber = $first; $lineNumber -le $last; $lineNumber++) {
    if ($lines[$lineNumber] -notmatch $trailer) { continue }
    $token = $Matches[1]
    $value = $Matches[3]
    if ($token -cnotmatch '^(?:[A-Za-z0-9]+(?:-[A-Za-z0-9]+)*|BREAKING CHANGE)$' -or
        ($token -match '^breaking[ -]change$' -and $token -cnotmatch '^BREAKING[ -]CHANGE$') -or
        $value.Length -eq 0) {
        throw "Invalid commit trailer on line $($lineNumber + 1)."
    }
}
