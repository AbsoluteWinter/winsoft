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
    $TxtSpecStatus.Text = (T 'Reading the specs of this PC...')
    Start-BackgroundJob -Script $SpecScanScript -Job @{} -OnDone {
        param($specResult, $specError)
        $SpecState.Busy = $false
        $BtnSpecRefresh.IsEnabled = $true
        if ($specError -or -not $specResult) {
            $BtnSpecCopy.IsEnabled = [bool]$SpecState.Sections
            $TxtSpecStatus.Text = (T 'The specs could not be read: {0}' $specError)
            return
        }
        $SpecState.Sections = @($specResult.Sections)
        $ListSpecLeft.ItemsSource  = [object[]]@($SpecState.Sections | Where-Object { $_.Column -eq 0 })
        $ListSpecRight.ItemsSource = [object[]]@($SpecState.Sections | Where-Object { $_.Column -eq 1 })
        $BtnSpecCopy.IsEnabled = $true
        $TxtSpecStatus.Text = (T 'Read at {0}. Nothing is sent anywhere.' $($specResult.Time.ToString('HH:mm')))
    }
}

$BtnSpecRefresh.Add_Click({ Update-SpecPage -Force })
$BtnSpecCopy.Add_Click({
    $specText = ConvertTo-SpecText -Sections $SpecState.Sections -IncludePrivate:([bool]$ChkSpecPrivate.IsChecked)
    # Another program can hold the clipboard open for a moment
    try { [System.Windows.Clipboard]::SetDataObject($specText, $true) }
    catch { $TxtSpecStatus.Text = (T 'The clipboard is in use by another program. Try again.'); return }
    $TxtSpecStatus.Text = if ($ChkSpecPrivate.IsChecked) { (T 'Copied, with serial number and network addresses.') } else { (T 'Copied, without serial number and network addresses.') }
})

function Update-AboutPage {
    # Uses the last scan result, so the UI thread never waits on a package manager
    $scan = $State.LastScan
    $wingetStatus = if ($scan -and $scan.WingetAvailable) {
        if ($scan.WingetVersion) { (T 'Installed ({0})' $($scan.WingetVersion)) } else { (T 'Installed') }
    } elseif (Test-WingetAvailable) { (T 'Installed (version not read yet)') } else { (T 'Not installed') }
    $chocoStatus = if (Test-ChocoAvailable) {
        if ($scan -and $scan.ChocoVersion) { (T 'Installed (v{0}, {1} packages)' $($scan.ChocoVersion) $($scan.ChocoIds.Count)) } else { (T 'Installed') }
    } else { (T 'Not installed') }
    $scoopStatus = if (Test-ScoopAvailable) {
        if ($scan -and $scan.ScoopVersion) { (T 'Installed (v{0}, {1} apps)' $($scan.ScoopVersion) $($scan.ScoopIds.Count)) } else { (T 'Installed') }
    } else { (T 'Not installed') }
    $groupCount     = @($Apps | ForEach-Object { $_.Group } | Select-Object -Unique).Count
    $installedCount = @($Apps | Where-Object { $_.InstallStatus -eq "Installed" }).Count

    $ListAbout.ItemsSource = [object[]]@(
        [PSCustomObject]@{ Label = (T 'Version'); Value = "$ScriptVersion ($ScriptReleaseDate)" }
        [PSCustomObject]@{ Label = (T 'Author'); Value = $ScriptAuthor }
        [PSCustomObject]@{ Label = (T 'License'); Value = 'MIT' }
        [PSCustomObject]@{ Label = (T 'Runs on'); Value = (T 'PowerShell {0}, as {1}' $($PSVersionTable.PSVersion) $(if ($IsElevated) { (T 'administrator') } else { (T 'standard user') })) }
        [PSCustomObject]@{ Label = (T 'App list'); Value = (T '{0} apps in {1} groups, {2} installed on this PC\nFrom: {3}' $($Apps.Count) $groupCount $installedCount $CatalogLabel) }
        [PSCustomObject]@{ Label = 'winget'; Value = $wingetStatus }
        [PSCustomObject]@{ Label = 'Chocolatey'; Value = $chocoStatus }
        [PSCustomObject]@{ Label = 'Scoop'; Value = $scoopStatus }
        [PSCustomObject]@{ Label = (T 'Settings file'); Value = $(if (Test-Path -LiteralPath $SettingsPath) { $SettingsPath } else { (T '{0}\nNot created yet: all settings are at their defaults' $SettingsPath) }) }
    )
}

$BtnAboutGitHub.Add_Click({ Start-Process $ScriptRepoUrl })
$BtnAboutIssues.Add_Click({ Start-Process "$ScriptRepoUrl/issues" })
