#!/usr/bin/env bash
set -euo pipefail

source_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf -- "${scratch}"' EXIT

index_entries() {
	git ls-files --stage -z | git hash-object --stdin
}

expect_refusal() {
	local expected=$1 before
	shift
	before=$(index_entries)
	if "$@" >"${scratch}/refusal.log" 2>&1; then
		printf 'Unexpected success: %s\n' "$*" >&2
		exit 1
	fi
	cat -- "${scratch}/refusal.log"
	grep -Fq -- "${expected}" "${scratch}/refusal.log"
	[[ "$(index_entries)" == "${before}" ]]
	printf 'Verified refusal and unchanged index: %s\n' "${expected}"
}

main() {
	local green red environment variable legacy marker
	environment=$(git rev-parse --local-env-vars)
	while IFS= read -r variable; do unset "${variable}"; done <<<"${environment}"
	git init --quiet --bare --initial-branch=main "${scratch}/remote.git"
	git clone --quiet --local "${scratch}/remote.git" "${scratch}/clone"
	cd -- "${scratch}/clone"
	git config --local user.name 'Hook Test'
	git config --local user.email 'fixture@example.invalid'
	git config --local commit.gpgSign false
	git config --local core.hooksPath .githooks
	mkdir -p tools tests
	cp -R -- "${source_root}/.githooks" .
	cp -- "${source_root}/.gitattributes" "${source_root}/.betterleaks.toml" .
	printf 'tests/Test-Value.Tests.ps1 export-ignore\n' >>.gitattributes
	cp -- "${source_root}"/tools/ProfileValidation{AnalyzerSettings,ModuleVersions}.psd1 tools/
	printf 'Write-Output 1\n' >'Get-Value [sample].ps1'
	cat >tests/Test-Value.Tests.ps1 <<'POWERSHELL'
Describe 'Revision contract' -Tag 'PrePush' {
    It 'returns the expected value and type' {
        $value = & (Join-Path $PSScriptRoot '../Get-Value [sample].ps1')
        $value | Should -BeOfType ([int])
        $value | Should -Be 1
        $env:GIT_DIR | Should -BeNullOrEmpty
        $env:GIT_INDEX_FILE | Should -BeNullOrEmpty
    }
}
Describe 'Slow fixture' {
    It 'is excluded from the fast suite' { throw 'slow suite ran' }
}
POWERSHELL
	git add -- .
	git add --chmod=+x -- .githooks/{commit-msg,pre-commit,pre-push}
	git commit -qm 'test(git): establish a revision contract' \
		-m $'Read the returned value.\nNote: the test also checks its type.\nRun the contract on the branch revision.'
	green=$(git rev-parse HEAD)

	marker=$(printf '%s' 'public hook test fixture' | git hash-object --stdin)
	printf 'Fixture documentation\n' >fixture.md
	git add -- fixture.md
	printf 'gh%s_%s\n' p "${marker:0:36}" >fixture.md
	bash .githooks/pre-commit
	git add -- fixture.md
	printf 'Fixture documentation\n' >fixture.md
	expect_refusal 'Staged changes contain a potential secret' git commit -qm 'test(git): check staged Markdown'
	git restore --staged -- fixture.md

	printf 'function Get-Value {\n' >'Get-Value [sample].ps1'
	git --literal-pathspecs add -- 'Get-Value [sample].ps1'
	printf 'Write-Output 1\n' >'Get-Value [sample].ps1'
	expect_refusal 'Get-Value [sample].ps1:1' git commit -qm 'test(git): check staged syntax'

	printf "function Get-Value { \$unusedValue = 1 }\n" >'Get-Value [sample].ps1'
	git --literal-pathspecs add -- 'Get-Value [sample].ps1'
	printf 'Write-Output 1\n' >'Get-Value [sample].ps1'
	expect_refusal 'PSUseDeclaredVarsMoreThanAssignments' git commit -qm 'test(git): check staged analysis'

	printf 'Write-Output 1   \n' >'Get-Value [sample].ps1'
	git --literal-pathspecs add -- 'Get-Value [sample].ps1'
	printf 'Write-Output 1\n' >'Get-Value [sample].ps1'
	expect_refusal 'trailing whitespace' git commit -qm 'test(git): check staged formatting'

	printf 'Write-Output (1+1)\n' >'Get-Value [sample].ps1'
	git --literal-pathspecs add -- 'Get-Value [sample].ps1'
	printf 'Write-Output 1\n' >'Get-Value [sample].ps1'
	expect_refusal 'PSUseConsistentWhitespace' git commit -qm 'test(git): check operator spacing'

	expect_refusal 'PSUseConsistentWhitespace' bash .githooks/pre-commit "${green}"
	printf 'Write-Output (1+1)\n' >tests/Get-DiffTest.ps1
	git add -- tests/Get-DiffTest.ps1
	git --literal-pathspecs restore --staged -- 'Get-Value [sample].ps1'
	expect_refusal 'PSUseConsistentWhitespace' bash .githooks/pre-commit "${green}"
	git restore --staged -- tests/Get-DiffTest.ps1

	printf '%s\n' 'Write-Output (1+1)' 'Write-Output 1' 'Write-Output 2' 'Write-Output 3' >legacy.ps1
	git add -- legacy.ps1
	legacy=$(git write-tree)
	git mv -- legacy.ps1 renamed.ps1
	bash .githooks/pre-commit "${legacy}"
	printf 'Write-Output (2+2)\n' >>renamed.ps1
	git add -- renamed.ps1
	expect_refusal 'PSUseConsistentWhitespace' bash .githooks/pre-commit "${legacy}"
	git rm -fq -- renamed.ps1

	printf 'Write-Output 2\n' >'Get-Value [sample].ps1'
	git --literal-pathspecs add -- 'Get-Value [sample].ps1'
	expect_refusal 'type(scope)' git commit -qm 'invalid message'
	expect_refusal 'Separate the body and footers' git commit -qm 'test(git): change the fixture result' \
		-m $'Exercise the pre-push check.\nRefs: #1'
	git commit -qm 'test(git): change the fixture result' \
		-m $'Return a different value.\nNote: the runner uses a clean clone.'
	red=$(git rev-parse HEAD)

	git switch --quiet --detach "${green}"
	GIT_DIR=.git GIT_INDEX_FILE=.git/index git push --quiet origin \
		"${green}:refs/heads/green" "${green}:refs/heads/equivalent" >"${scratch}/push.log" 2>&1
	[[ "$(grep -c '^Testing ' "${scratch}/push.log")" == 1 ]]
	[[ "$(git --git-dir="${scratch}/remote.git" rev-parse refs/heads/equivalent)" == "${green}" ]]
	[[ "$(git --git-dir="${scratch}/remote.git" rev-parse refs/heads/green)" == "${green}" ]]
	expect_refusal 'The PrePush tests must run and pass' git push origin "${green}:refs/heads/another" "${red}:refs/heads/red"
	if git --git-dir="${scratch}/remote.git" show-ref --verify --quiet refs/heads/another ||
		git --git-dir="${scratch}/remote.git" show-ref --verify --quiet refs/heads/red; then
		printf 'A refused push updated a destination branch.\n' >&2
		exit 1
	fi
	printf 'Verified valid commit and push, and rejection of the red non-HEAD revision %s.\n' "${red}"
}

main "$@"
