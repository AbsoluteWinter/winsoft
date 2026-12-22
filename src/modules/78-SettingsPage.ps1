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
$CmbMinAge.ItemsSource = @($AgeChoices | ForEach-Object { "$_ days" })
$CmbMinAge.SelectedIndex = [array]::IndexOf($AgeChoices, $Settings.MinAgeDays)
$CmbMinAge.Add_SelectionChanged({ $Settings.MinAgeDays = $AgeChoices[$CmbMinAge.SelectedIndex]; Update-Settings })

function Update-ProjectList { $LstProjects.ItemsSource = @(Get-ProjectFolders) }
Update-ProjectList
$LstProjects.Add_SelectionChanged({ $BtnProjectRemove.IsEnabled = ($null -ne $LstProjects.SelectedItem) })

$BtnProjectAdd.Add_Click({
    $folder = Select-Folder -Description 'Choose a folder that holds your projects'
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
    $folder = Select-Folder -Description 'Choose where Group Policy backups are kept' -Start $Settings.PolicyFolder
    if (-not $folder) { return }
    $Settings.PolicyFolder = $folder
    $TxtPolicyFolder.Text = $folder
    Update-Settings
})
