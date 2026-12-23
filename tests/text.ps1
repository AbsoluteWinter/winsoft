<#
.SYNOPSIS
Test the translated texts: lookup, code for other processes, and the language setting.

.DESCRIPTION
Run it on Windows:  powershell -NoProfile -ExecutionPolicy Bypass -File tests\text.ps1
Nothing is installed. It uses the built script (scripts/build.py writes it), and one temporary file.
#>
param([string]$RepoRoot = $(if ($env:WINSOFT_REPO) { $env:WINSOFT_REPO } else { Split-Path -Parent $PSScriptRoot }))
$ErrorActionPreference = 'Stop'
$script:failures = 0
function Assert { param([bool]$Condition, [string]$What) if ($Condition) { "ok    $What" } else { $script:failures++; "FAIL  $What" } }
function Get-ParseErrorCount {
    param([string]$Code)
    $parseErrors = $null
    [void][Management.Automation.Language.Parser]::ParseInput($Code, [ref]$null, [ref]$parseErrors)
    return $parseErrors.Count
}

$SettingsPath = Join-Path ([IO.Path]::GetTempPath()) "winsoft-test-$([guid]::NewGuid().ToString('N')).json"
$built = [IO.File]::ReadAllText((Join-Path $RepoRoot 'build\winsoft.ps1'))
$EmbeddedTextsJson = [regex]::Match($built, "(?s)\`$EmbeddedTextsJson = @'\r?\n(.*?)\r?\n'@").Groups[1].Value
foreach ($m in '10-Common', '11-Text', '12-Settings', '13-Language', '20-Bootstrap', '30-ScriptGen', '44-CleanEngine', '46-GroupPolicy', '49-Tweaks') {
    # Everything in 44 that is not a type or a worker is only defined, not run
    $code = [IO.File]::ReadAllText((Join-Path $RepoRoot "src\modules\$m.ps1")).Replace('#{EmbeddedTexts}', '')
    if ($m -eq '44-CleanEngine') { $code = [regex]::Match($code, "(?s)\`$CompactWorkerCode = @'.*?\r?\n'@").Value }
    if ($m -eq '12-Settings') { $code = $code -replace '(?m)^\$SettingsPath = .*$', '' }
    . ([scriptblock]::Create($code))
}

try {
    # Setting
    Assert ($Settings.Language -eq 'auto') 'without a settings file the language is automatic'
    $Settings.Language = 'vi'
    Save-WinsoftSettings $Settings
    Assert ((Read-WinsoftSettings).Language -eq 'vi') 'the language is saved and read again'
    [IO.File]::WriteAllText($SettingsPath, '{"language":"xx"}')
    Assert ((Read-WinsoftSettings).Language -eq 'auto') 'an unknown language becomes automatic'
    Assert ((Resolve-Language 'en') -eq 'en' -and @($LanguageNames.Keys) -contains (Resolve-Language 'auto')) 'automatic becomes a known language'

    # Lookup
    $TextTable.Clear()
    Assert ((T 'Found {0} usable\nfiles' 3) -eq "Found 3 usable`nfiles") 'a text without translation stays English'
    $pairs = ($EmbeddedTextsJson | ConvertFrom-Json).vi
    for ($i = 0; $i + 1 -lt $pairs.Count; $i += 2) { $TextTable[$pairs[$i]] = $pairs[$i + 1] }
    Assert ($TextTable.Count -gt 500) "Vietnamese texts are loaded ($($TextTable.Count))"
    Assert ((T 'Settings') -eq "C$([char]0xE0)i $([char]0x0111)$([char]0x1EB7)t") 'accents arrive intact'
    $badFields = @($TextTable.Keys | Where-Object { try { $null = $TextTable[$_] -f (0..9); $false } catch { $_.Exception.Message -and $true } })
    # Only texts that are used with values need to be valid formats; all of them are today
    Assert ($badFields.Count -eq 0) "every translation can be formatted $badFields"

    # Code for other processes
    $worker = Get-WorkerCode "param([string]`$Name)`r`nT 'Settings'`r`nT 'Failed: {0}' `$Name"
    Assert ((Get-ParseErrorCount $worker) -eq 0) 'worker code parses'
    $out = @(& ([scriptblock]::Create($worker)) -Name 'abc')
    Assert ($out[0] -eq (T 'Settings') -and $out[1] -eq (T 'Failed: {0}' 'abc')) 'worker code is translated'
    foreach ($w in 'CompactWorkerCode', 'PolicyWorkerCode', 'TweakWorkerCode') {
        $code = Get-WorkerCode (Get-Variable $w -ValueOnly)
        Assert ((Get-ParseErrorCount $code) -eq 0 -and $code.StartsWith('param(')) "$w parses and starts with param()"
    }

    # A generated install script with every package manager
    $apps = foreach ($s in 'winget', 'pip', 'choco', 'scoop') { [PSCustomObject]@{ Id = "test-$s"; Name = "It's $s"; Manager = $s; Source = 'main' } }
    foreach ($silent in $true, $false) {
        $install = (Get-InstallScriptContent -SelectedList $apps -Silent:$silent) -join "`r`n"
        Assert ((Get-ParseErrorCount $install) -eq 0) "install script parses (silent: $silent)"
        Assert ($install.Contains((T 'Summary')) -and -not $install.Contains('#{')) "install script has the translations (silent: $silent)"
        # Every T '...' in it must find a text
        $missing = @([regex]::Matches($install, "\bT '((?:[^']|'')+)'") | ForEach-Object { $_.Groups[1].Value } | Where-Object { $TextTable.ContainsKey($_.Replace("''", "'")) -and -not $install.Contains("`$TextTable['$_']") })
        Assert ($missing.Count -eq 0) "install script brings every text it uses $missing"
    }
}
finally { Remove-Item -LiteralPath $SettingsPath -Force -ErrorAction SilentlyContinue }
if ($script:failures) { "$($script:failures) test(s) failed"; exit 1 }
'All tests passed'
