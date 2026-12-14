if ($PSVersionTable.PSVersion.ToString() -eq '7.2.11') {
    Describe 'Required Profile quality check' {
        It 'blocks the pull request when one runtime reports an inconclusive test' {
            Set-ItResult -Inconclusive -Because 'Negative control for the required GitHub check.'
        }
    }
}
