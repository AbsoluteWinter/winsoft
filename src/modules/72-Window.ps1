# ==============================================================================
# WPF XAML
# ==============================================================================
#{MainWindowXaml}

$Reader = (New-Object System.Xml.XmlNodeReader $XAML)
$Window = [Windows.Markup.XamlReader]::Load($Reader)

$TxtSearch              = $Window.FindName("TxtSearch")
$TxtSearchHint          = $Window.FindName("TxtSearchHint")
$CmbGroup               = $Window.FindName("CmbGroup")
$CmbTag                 = $Window.FindName("CmbTag")
$CmbStatus              = $Window.FindName("CmbStatus")
$CmbSource              = $Window.FindName("CmbSource")
$ChkSelectedOnly        = $Window.FindName("ChkSelectedOnly")
$BtnReset               = $Window.FindName("BtnReset")
$GridApps               = $Window.FindName("GridApps")
$PanelEmpty             = $Window.FindName("PanelEmpty")
$ChkHeaderSelect        = $Window.FindName("ChkHeaderSelect")
$BtnSelectVisible       = $Window.FindName("BtnSelectVisible")
$BtnDeselectAll         = $Window.FindName("BtnDeselectAll")
$TxtStatus              = $Window.FindName("TxtStatus")
$TxtSelectionHint       = $Window.FindName("TxtSelectionHint")
$BtnRefreshInstalled    = $Window.FindName("BtnRefreshInstalled")
$BtnImport              = $Window.FindName("BtnImport")
$BtnAbout               = $Window.FindName("BtnAbout")
$BtnExport              = $Window.FindName("BtnExport")
$BtnInstall             = $Window.FindName("BtnInstall")
$PresetPanel            = $Window.FindName("PresetPanel")
$ChkSkipInstalledPreset = $Window.FindName("ChkSkipInstalledPreset")
$ChkRunAsAdmin          = $Window.FindName("ChkRunAsAdmin")
$DotWinget              = $Window.FindName("DotWinget")
$DotChoco               = $Window.FindName("DotChoco")
$DotScoop               = $Window.FindName("DotScoop")
$TxtWingetState         = $Window.FindName("TxtWingetState")
$TxtChocoState          = $Window.FindName("TxtChocoState")
$TxtScoopState          = $Window.FindName("TxtScoopState")
$BtnSetupWinget         = $Window.FindName("BtnSetupWinget")
$BtnSetupChoco          = $Window.FindName("BtnSetupChoco")
$BtnSetupScoop          = $Window.FindName("BtnSetupScoop")

# Fit small screens (for example 1366 x 768 laptops)
$workArea = [System.Windows.SystemParameters]::WorkArea
if ($Window.Height -gt $workArea.Height) { $Window.Height = [Math]::Max($Window.MinHeight, $workArea.Height - 10) }
if ($Window.Width -gt $workArea.Width) { $Window.Width = [Math]::Max($Window.MinWidth, $workArea.Width - 10) }

if ($IsElevated) {
    # Child windows inherit elevation anyway, so show that honestly
    $ChkRunAsAdmin.IsChecked = $true
    $ChkRunAsAdmin.IsEnabled = $false
    $ChkRunAsAdmin.ToolTip = "This window already runs as administrator, so installs will too."
}

$CmbStatus.ItemsSource = @("All statuses", "Not Installed", "Installed", "Unknown")
$CmbStatus.SelectedIndex = 0

