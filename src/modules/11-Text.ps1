# ==============================================================================
# Text.ps1 - translated texts
#
# The English text in the code is the key:  T 'Found {0} items' $count
# Translations are in src/lang/<code>.json. The build stops when one is missing.
#   \n in a text is a new line; {0}, {1} are replaced by the values after the text.
#   Use single quotes, so the build can find the text.
# Never translate text that the code compares (InstallStatus, Level, Kind, Category): keep
# the English value and translate it where it is shown.
# ==============================================================================

# Empty = English. Case matters: "Not Installed" and "Not installed" are two texts.
$TextTable = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([StringComparer]::Ordinal)

function T {
    # Also copied, as text, into background jobs and generated scripts: use nothing but $TextTable
    param([string]$Text)
    if ($null -ne $TextTable -and $TextTable.ContainsKey($Text)) { $Text = $TextTable[$Text] }
    $Text = $Text.Replace('\n', "`n")
    if ($args.Count -gt 0) { return ($Text -f $args) }
    return $Text
}

function Get-TextCode {
    <#
    .SYNOPSIS
    PowerShell code that defines T and the translations a piece of code uses.

    .DESCRIPTION
    For code that runs in another process: install scripts, setup windows, elevated workers.
    Save the result as UTF-8 with a byte order mark, or PowerShell 5.1 misreads the accents.

    .PARAMETER Code
    The code that calls T.
    #>
    [OutputType([string])]
    param([string]$Code)
    $textLines = New-Object System.Collections.Generic.List[string]
    $textLines.Add("function T {$(${function:T})}")
    $textLines.Add('$TextTable = New-Object ''System.Collections.Generic.Dictionary[string,string]'' ([StringComparer]::Ordinal)')
    foreach ($key in $TextTable.Keys) {
        $literal = ConvertTo-PsSingleQuoted $key
        if ($Code.Contains($literal)) { $textLines.Add("`$TextTable[$literal] = $(ConvertTo-PsSingleQuoted $TextTable[$key])") }
    }
    return ($textLines -join "`r`n") + "`r`n"
}

function Get-WorkerCode {
    # Worker scripts start with a one-line param(), which has to stay the first statement
    [OutputType([string])]
    param([string]$Code)
    $cut = $Code.IndexOf("`n") + 1
    return $Code.Substring(0, $cut) + (Get-TextCode $Code) + $Code.Substring($cut)
}
