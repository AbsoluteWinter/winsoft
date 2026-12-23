# ==============================================================================
# Language.ps1 - load the settings and the texts of the chosen language
# To add a language: src/lang/<code>.json, a line here, and the code in Read-WinsoftSettings.
# ==============================================================================
#{EmbeddedTexts}

# Names in their own language. Accents as character codes, because this file is plain ASCII.
$LanguageNames = [ordered]@{
    en = 'English'
    vi = "Ti$([char]0x1EBF)ng Vi$([char]0x1EC7)t"
}

function Resolve-Language {
    # 'auto' becomes the display language of Windows, or English when there is no translation
    param([string]$Choice)
    if ($Choice -ne 'auto') { return $Choice }
    $windowsLanguage = [Globalization.CultureInfo]::CurrentUICulture.TwoLetterISOLanguageName
    if (@($LanguageNames.Keys) -contains $windowsLanguage) { return $windowsLanguage }
    return 'en'
}

$Settings = Read-WinsoftSettings
$Language = Resolve-Language $Settings.Language
$embeddedLanguage = ($EmbeddedTextsJson | ConvertFrom-Json).PSObject.Properties[$Language]
if ($embeddedLanguage) {
    # A flat list (text, translation, text, translation...): as JSON properties, two texts that
    # differ only in upper and lower case would clash in PowerShell 5.1
    $pairs = $embeddedLanguage.Value
    for ($i = 0; $i + 1 -lt $pairs.Count; $i += 2) { $TextTable[$pairs[$i]] = $pairs[$i + 1] }
}
