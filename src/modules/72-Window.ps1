# ==============================================================================
# WPF XAML
# ==============================================================================
#{MainWindowXaml}

$Reader = (New-Object System.Xml.XmlNodeReader $XAML)
$Window = [Windows.Markup.XamlReader]::Load($Reader)

# Every x:Name in MainWindow.xaml becomes a variable with the same name
$XAML.SelectNodes("//@*[local-name()='Name' and namespace-uri()='http://schemas.microsoft.com/winfx/2006/xaml']") | ForEach-Object {
    $element = $Window.FindName($_.Value)
    if ($element) { Set-Variable -Name $_.Value -Value $element }
}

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

