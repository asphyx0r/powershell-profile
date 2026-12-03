$ColorNames = @(
    'Black'
    'Red'
    'Green'
    'Yellow'
    'Blue'
    'Magenta'
    'Cyan'
    'White'
    'BrightBlack'
    'BrightRed'
    'BrightGreen'
    'BrightYellow'
    'BrightBlue'
    'BrightMagenta'
    'BrightCyan'
    'BrightWhite'
)

foreach ($ColorName in $ColorNames) {
    $Color = $PSStyle.Foreground.$ColorName

    '{0,-14} {1}Exemple de texte{2}' -f `
        $ColorName,
        $Color,
        $PSStyle.Reset
}