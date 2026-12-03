@{
    IncludeDefaultRules = $true
    # Le contrôle Parser indépendant vérifie aussi toutes les erreurs de syntaxe.
    Severity = @('Error', 'Warning', 'Information')
    # UTF-8 sans BOM : format du profil d'origine, destiné exclusivement à PS 7.
    # Les exceptions de noms historiques sont locales aux deux fonctions concernées.
    ExcludeRules = @('PSUseBOMForUnicodeEncodedFile')
}
