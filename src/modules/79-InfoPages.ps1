# ==============================================================================
# PAGES: This PC and About
# ==============================================================================

$SpecState = @{ Busy = $false; Sections = $null }

function Update-SpecPage {
    # The first visit reads the specs; later visits show the same result until Refresh
    param([switch]$Force)
    if ($SpecState.Busy -or ($SpecState.Sections -and -not $Force)) { return }
    $SpecState.Busy = $true
    $BtnSpecRefresh.IsEnabled = $false
    $BtnSpecCopy.IsEnabled = $false
    $TxtSpecStatus.Text = 'Reading the specs of this PC...'
    Start-BackgroundJob -Script $SpecScanScript -Job @{} -OnDone {
        param($specResult, $specError)
        $SpecState.Busy = $false
        $BtnSpecRefresh.IsEnabled = $true
        if ($specError -or -not $specResult) {
            $BtnSpecCopy.IsEnabled = [bool]$SpecState.Sections
            $TxtSpecStatus.Text = "The specs could not be read: $specError"
            return
        }
        $SpecState.Sections = @($specResult.Sections)
        $ListSpecLeft.ItemsSource  = [object[]]@($SpecState.Sections | Where-Object { $_.Column -eq 0 })
        $ListSpecRight.ItemsSource = [object[]]@($SpecState.Sections | Where-Object { $_.Column -eq 1 })
        $BtnSpecCopy.IsEnabled = $true
        $TxtSpecStatus.Text = "Read at $($specResult.Time.ToString('HH:mm')). Nothing is sent anywhere."
    }
}

$BtnSpecRefresh.Add_Click({ Update-SpecPage -Force })
$BtnSpecCopy.Add_Click({
    $specText = ConvertTo-SpecText -Sections $SpecState.Sections -IncludePrivate:([bool]$ChkSpecPrivate.IsChecked)
    # Another program can hold the clipboard open for a moment
    try { [System.Windows.Clipboard]::SetDataObject($specText, $true) }
    catch { $TxtSpecStatus.Text = 'The clipboard is in use by another program. Try again.'; return }
    $TxtSpecStatus.Text = if ($ChkSpecPrivate.IsChecked) { 'Copied, with serial number and network addresses.' } else { 'Copied, without serial number and network addresses.' }
})

function Update-AboutPage {
    # Uses the last scan result, so the UI thread never waits on a package manager
    $scan = $State.LastScan
    $wingetStatus = if ($scan -and $scan.WingetAvailable) {
        if ($scan.WingetVersion) { "Installed ($($scan.WingetVersion))" } else { "Installed" }
    } elseif (Test-WingetAvailable) { "Installed (version not read yet)" } else { "Not installed" }
    $chocoStatus = if (Test-ChocoAvailable) {
        if ($scan -and $scan.ChocoVersion) { "Installed (v$($scan.ChocoVersion), $($scan.ChocoIds.Count) packages)" } else { "Installed" }
    } else { "Not installed" }
    $scoopStatus = if (Test-ScoopAvailable) {
        if ($scan -and $scan.ScoopVersion) { "Installed (v$($scan.ScoopVersion), $($scan.ScoopIds.Count) apps)" } else { "Installed" }
    } else { "Not installed" }
    $groupCount     = @($Apps | ForEach-Object { $_.Group } | Select-Object -Unique).Count
    $installedCount = @($Apps | Where-Object { $_.InstallStatus -eq "Installed" }).Count

    $ListAbout.ItemsSource = [object[]]@(
        [PSCustomObject]@{ Label = 'Version'; Value = "$ScriptVersion ($ScriptReleaseDate)" }
        [PSCustomObject]@{ Label = 'Author'; Value = $ScriptAuthor }
        [PSCustomObject]@{ Label = 'License'; Value = 'MIT' }
        [PSCustomObject]@{ Label = 'Runs on'; Value = "PowerShell $($PSVersionTable.PSVersion), as $(if ($IsElevated) { 'administrator' } else { 'standard user' })" }
        [PSCustomObject]@{ Label = 'App list'; Value = "$($Apps.Count) apps in $groupCount groups, $installedCount installed on this PC`nFrom: $CatalogLabel" }
        [PSCustomObject]@{ Label = 'winget'; Value = $wingetStatus }
        [PSCustomObject]@{ Label = 'Chocolatey'; Value = $chocoStatus }
        [PSCustomObject]@{ Label = 'Scoop'; Value = $scoopStatus }
        [PSCustomObject]@{ Label = 'Settings file'; Value = $(if (Test-Path -LiteralPath $SettingsPath) { $SettingsPath } else { "$SettingsPath`nNot created yet: all settings are at their defaults" }) }
    )
}

$BtnAboutGitHub.Add_Click({ Start-Process $ScriptRepoUrl })
$BtnAboutIssues.Add_Click({ Start-Process "$ScriptRepoUrl/issues" })
