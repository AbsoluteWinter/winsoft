# ==============================================================================
# PAGE: Settings
# ==============================================================================

foreach ($radio in @($RadSmart, $RadRecycle, $RadPermanent)) {
    $radio.IsChecked = ($radio.Tag -eq $Settings.DeleteMode)
    # Added after the start value is set, so opening the window does not write the file
    $radio.Add_Checked({ $Settings.DeleteMode = [string]$this.Tag; Update-Settings })
}

$AgeChoices = @(0, 7, 14, 30, 60, 90, 180, 365)
if ($AgeChoices -notcontains $Settings.MinAgeDays) { $AgeChoices = @($AgeChoices + $Settings.MinAgeDays | Sort-Object) }
$CmbMinAge.ItemsSource = @($AgeChoices | ForEach-Object { (T '{0} days' $_) })
$CmbMinAge.SelectedIndex = [array]::IndexOf($AgeChoices, $Settings.MinAgeDays)
$CmbMinAge.Add_SelectionChanged({ $Settings.MinAgeDays = $AgeChoices[$CmbMinAge.SelectedIndex]; Update-Settings })

function Update-ProjectList { $LstProjects.ItemsSource = @(Get-ProjectFolders) }
Update-ProjectList
$LstProjects.Add_SelectionChanged({ $BtnProjectRemove.IsEnabled = ($null -ne $LstProjects.SelectedItem) })

$BtnProjectAdd.Add_Click({
    $folder = Select-Folder -Description (T 'Choose a folder that holds your projects')
    if (-not $folder) { return }
    if (@(Get-ProjectFolders) -contains $folder) { return }
    $Settings.ProjectFolders = [string[]]@(@(Get-ProjectFolders) + $folder)
    Update-Settings
    Update-ProjectList
})
$BtnProjectRemove.Add_Click({
    $gone = [string]$LstProjects.SelectedItem
    $Settings.ProjectFolders = [string[]]@(Get-ProjectFolders | Where-Object { $_ -ne $gone })
    Update-Settings
    Update-ProjectList
})

$TxtPolicyFolder.Text = $Settings.PolicyFolder
$BtnPolicyFolderChange.Add_Click({
    $folder = Select-Folder -Description (T 'Choose where Group Policy backups are kept') -Start $Settings.PolicyFolder
    if (-not $folder) { return }
    $Settings.PolicyFolder = $folder
    $TxtPolicyFolder.Text = $folder
    Update-Settings
})

# --- Language
$LanguageCodes = @('auto') + @($LanguageNames.Keys)
$CmbLanguage.ItemsSource = @(T 'Same as Windows') + @($LanguageNames.Values)
$CmbLanguage.SelectedIndex = [Math]::Max(0, [array]::IndexOf($LanguageCodes, $Settings.Language))

function Test-WorkRunning {
    # Work that reports back to this window, so the window must not be replaced now
    return [bool]($State.ScanRunspace -or $State.SetupProcess -or $CleanState.Busy -or $SpecState.Busy -or $PolicyState.Process -or $TweakUi.Process -or -not $BtnLgpoDownload.IsEnabled)
}

$CmbLanguage.Add_SelectionChanged({
    $newLanguage = $LanguageCodes[$CmbLanguage.SelectedIndex]
    if ($newLanguage -eq $Settings.Language) { return }
    if (Test-WorkRunning) {
        Show-Message -Text (T 'Something is still running. Change the language when it is finished.') -Title (T 'Language') | Out-Null
        $CmbLanguage.SelectedIndex = [array]::IndexOf($LanguageCodes, $Settings.Language)
        return
    }
    $Settings.Language = $newLanguage
    Update-Settings
    if ((Resolve-Language $newLanguage) -eq $Language) { return }
    # The texts are filled in when the window is built, so build it again
    $State.Reopen = $true
    # Close after the open list is gone, or a tooltip of this window can stay on the screen
    $null = $Window.Dispatcher.BeginInvoke([Windows.Threading.DispatcherPriority]::ApplicationIdle, [Action]{ $Window.Close() })
})
