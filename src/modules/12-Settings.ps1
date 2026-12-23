# ==============================================================================
# Settings.ps1 - user settings, kept in %APPDATA%\Winsoft\settings.json
# The file is only written when the user changes something.
# ==============================================================================

$SettingsPath = Join-Path $env:APPDATA 'Winsoft\settings.json'

function Read-WinsoftSettings {
    <#
    .SYNOPSIS
    Load settings.json. Missing or invalid values fall back to the defaults.

    .OUTPUTS
    Hashtable with DeleteMode (smart, recycle, permanent), MinAgeDays, ProjectFolders,
    PolicyFolder, LgpoPath and Language.
    #>
    [OutputType([hashtable])]
    param([string]$Path = $SettingsPath)

    $settings = @{
        DeleteMode     = 'smart'
        MinAgeDays     = 30
        ProjectFolders = $null      # $null = not chosen yet, use Get-DefaultProjectFolders
        PolicyFolder   = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'Winsoft\Group Policy'
        LgpoPath       = ''
        Language       = 'auto'     # auto = follow Windows, or a code from 13-Language.ps1
    }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $settings }
    try { $doc = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json }
    catch { return $settings }
    if ($null -eq $doc) { return $settings }

    $mode = [string](Get-JsonValue $doc 'delete_mode' '')
    if (@('smart', 'recycle', 'permanent') -contains $mode) { $settings.DeleteMode = $mode }
    $age = 0
    if ([int]::TryParse([string](Get-JsonValue $doc 'min_age_days' ''), [ref]$age) -and $age -ge 0 -and $age -le 3650) { $settings.MinAgeDays = $age }
    if ($doc.PSObject.Properties['project_folders'] -and $null -ne $doc.project_folders) {
        $settings.ProjectFolders = [string[]]@($doc.project_folders | Where-Object { $_ })
    }
    $settings.PolicyFolder = [string](Get-JsonValue $doc 'policy_folder' $settings.PolicyFolder)
    $settings.LgpoPath     = [string](Get-JsonValue $doc 'lgpo_path' '')
    $lang = [string](Get-JsonValue $doc 'language' '')
    if (@('auto', 'en', 'vi') -contains $lang) { $settings.Language = $lang }
    return $settings
}

function Save-WinsoftSettings {
    param([Parameter(Mandatory)][hashtable]$Settings, [string]$Path = $SettingsPath)
    $doc = [ordered]@{
        schema_version  = 1
        delete_mode     = $Settings.DeleteMode
        min_age_days    = $Settings.MinAgeDays
        project_folders = $Settings.ProjectFolders
        policy_folder   = $Settings.PolicyFolder
        lgpo_path       = $Settings.LgpoPath
        language        = $Settings.Language
    }
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { $null = New-Item -ItemType Directory -Path $dir -Force -ErrorAction Stop }
    ConvertTo-Json -InputObject $doc -Depth 4 | Set-Content -LiteralPath $Path -Encoding UTF8 -ErrorAction Stop
}

function Get-DefaultProjectFolders {
    # Usual places for code: in the user profile, and in the root of every fixed drive
    $candidates = New-Object System.Collections.Generic.List[string]
    foreach ($n in @('source\repos', 'Projects', 'repos', 'dev', 'code', 'src', 'GitHub', 'Documents\GitHub', 'Documents\Projects')) {
        $candidates.Add((Join-Path $env:USERPROFILE $n))
    }
    foreach ($d in [IO.DriveInfo]::GetDrives()) {
        if ($d.DriveType -ne [IO.DriveType]::Fixed) { continue }
        foreach ($n in @('Projects', 'repos', 'dev', 'code', 'src', 'GitHub')) { $candidates.Add($d.Name + $n) }
    }
    return [string[]]@($candidates | Where-Object { [IO.Directory]::Exists($_) } | Select-Object -Unique)
}
