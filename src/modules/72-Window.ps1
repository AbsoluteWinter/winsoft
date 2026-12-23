# ==============================================================================
# WPF XAML
# ==============================================================================
#{MainWindowXaml}

# Translate the window before it is loaded. Bindings and texts without a translation stay.
foreach ($attribute in @($XAML.SelectNodes('//@Text | //@Content | //@ToolTip | //@Header'))) {
    if (-not $attribute.Value.StartsWith('{')) { $attribute.Value = T $attribute.Value }
}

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
    $ChkRunAsAdmin.ToolTip = (T 'This window already runs as administrator, so installs will too.')
}

$CmbStatus.ItemsSource = @((T 'All statuses'), (T 'Not Installed'), (T 'Installed'), (T 'Unknown'))
$CmbStatus.SelectedIndex = 0

