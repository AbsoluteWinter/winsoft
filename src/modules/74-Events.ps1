# ==============================================================================
# EVENT HANDLERS
# ==============================================================================

# Search waits 200 ms after the last key press before filtering
$SearchTimer = New-Object System.Windows.Threading.DispatcherTimer
$SearchTimer.Interval = [TimeSpan]::FromMilliseconds(200)
$SearchTimer.Add_Tick({
    $SearchTimer.Stop()
    $CollectionView.Refresh()
    Update-Status
})
$TxtSearch.Add_TextChanged({
    $TxtSearchHint.Visibility = if ([string]::IsNullOrEmpty($TxtSearch.Text)) { 'Visible' } else { 'Collapsed' }
    $SearchTimer.Stop(); $SearchTimer.Start()
})
$TxtSearch.Add_KeyDown({
    param($sender, $e)
    if ($e.Key -eq [System.Windows.Input.Key]::Escape) { $TxtSearch.Text = ""; $e.Handled = $true }
    elseif ($e.Key -eq [System.Windows.Input.Key]::Down) { $GridApps.Focus() | Out-Null; $e.Handled = $true }
})

$CmbGroup.Add_SelectionChanged({ $CollectionView.Refresh(); Update-Status })
$CmbTag.Add_SelectionChanged({ $CollectionView.Refresh(); Update-Status })
$CmbStatus.Add_SelectionChanged({ $CollectionView.Refresh(); Update-Status })
$CmbSource.Add_SelectionChanged({ $CollectionView.Refresh(); Update-Status })
$ChkSelectedOnly.Add_Checked({ $CollectionView.Refresh(); Update-Status })
$ChkSelectedOnly.Add_Unchecked({ $CollectionView.Refresh(); Update-Status })

$BtnReset.Add_Click({ Reset-Filters })
$BtnRefreshInstalled.Add_Click({ Start-InstalledAppsScan })
$BtnSetupWinget.Add_Click({ Start-ManagerSetup -Which 'winget' })
$BtnSetupChoco.Add_Click({ Start-ManagerSetup -Which 'choco' })
$BtnSetupScoop.Add_Click({ Start-ManagerSetup -Which 'scoop' })

$BtnSelectVisible.Add_Click({
    foreach ($item in $CollectionView) { $item.IsSelected = $true }
    Update-Status
})

if ($ChkHeaderSelect) { $ChkHeaderSelect.Add_Click({
    if ($State.UpdatingHeader) { return }
    # From "none" or "some ticked" a click ticks all visible rows; from "all" it clears them
    $selectAll = [bool]$ChkHeaderSelect.IsChecked
    foreach ($item in $CollectionView) { $item.IsSelected = $selectAll }
    Update-Status
}) }

$BtnDeselectAll.Add_Click({
    foreach ($item in $Apps) { $item.IsSelected = $false }
    if ($ChkSelectedOnly.IsChecked) { $CollectionView.Refresh() }
    Update-Status
})

# Row checkboxes
$GridApps.AddHandler([System.Windows.Controls.Primitives.ToggleButton]::CheckedEvent, [System.Windows.RoutedEventHandler]{ Update-Status })
$GridApps.AddHandler([System.Windows.Controls.Primitives.ToggleButton]::UncheckedEvent, [System.Windows.RoutedEventHandler]{ Update-Status })

# Group header tick box: ticks every shown app of the group, or unticks them when all are ticked
$GridApps.AddHandler([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent, [System.Windows.RoutedEventHandler]{
    param($sender, $e)
    $box = $e.OriginalSource
    if (-not ($box -is [System.Windows.Controls.CheckBox])) { return }
    $viewGroup = $box.DataContext
    if (-not ($viewGroup -is [System.Windows.Data.CollectionViewGroup])) { return }
    $groupItems = @($viewGroup.Items)
    $tickGroup = @($groupItems | Where-Object { -not $_.IsSelected }).Count -gt 0
    foreach ($groupApp in $groupItems) { $groupApp.IsSelected = $tickGroup }
    if ($ChkSelectedOnly.IsChecked) { $CollectionView.Refresh() }
    Update-Status
    $e.Handled = $true
})

if ($BtnExpandGroups) { $BtnExpandGroups.Add_Click({ [BatchInstallerV23.AppGroup]::SetAllExpanded($true) }) }
if ($BtnCollapseGroups) { $BtnCollapseGroups.Add_Click({ [BatchInstallerV23.AppGroup]::SetAllExpanded($false) }) }

# Column sort: sort inside each group and keep the groups in A-Z order
$GridApps.Add_Sorting({
    param($sender, $e)
    $e.Handled = $true
    $sortColumn = $e.Column
    if ([string]::IsNullOrEmpty($sortColumn.SortMemberPath)) { return }
    $newDirection = if ($sortColumn.SortDirection -eq [System.ComponentModel.ListSortDirection]::Ascending) {
        [System.ComponentModel.ListSortDirection]::Descending
    } else { [System.ComponentModel.ListSortDirection]::Ascending }
    foreach ($otherColumn in $GridApps.Columns) { if ($otherColumn -ne $sortColumn) { $otherColumn.SortDirection = $null } }
    Set-AppSort -Property $sortColumn.SortMemberPath -Direction $newDirection
    $sortColumn.SortDirection = $newDirection
})

# Double-click a row (not the header or the checkbox) to tick it
$GridApps.Add_MouseDoubleClick({
    param($sender, $e)
    $source = $e.OriginalSource
    if (Get-VisualAncestor -Start $source -Type ([System.Windows.Controls.Primitives.ToggleButton])) { return }
    if (-not (Get-VisualAncestor -Start $source -Type ([System.Windows.Controls.DataGridRow]))) { return }
    Switch-CurrentRow
    $e.Handled = $true
})

# Space ticks the current row
$GridApps.Add_PreviewKeyDown({
    param($sender, $e)
    # Only on rows: Space on a group header opens, closes or ticks the group as usual
    if ($e.Key -ne [System.Windows.Input.Key]::Space) { return }
    if (-not (Get-VisualAncestor -Start $e.OriginalSource -Type ([System.Windows.Controls.DataGridRow]))) { return }
    Switch-CurrentRow
    $e.Handled = $true
})

# Ctrl+F jumps to the search box
$Window.Add_PreviewKeyDown({
    param($sender, $e)
    $ctrl = ([System.Windows.Input.Keyboard]::Modifiers -band [System.Windows.Input.ModifierKeys]::Control) -ne 0
    if ($ctrl -and $e.Key -eq [System.Windows.Input.Key]::F) {
        $NavApps.IsChecked = $true
        $TxtSearch.Focus() | Out-Null
        $TxtSearch.SelectAll()
        $e.Handled = $true
    }
})

$BtnImport.Add_Click({
    $openDialog = New-Object Microsoft.Win32.OpenFileDialog
    $openDialog.Title  = (T 'Select UniGetUI JSON Export File')
    $openDialog.Filter = (T 'UniGetUI lists (*.json;*.ubundle)|*.json;*.ubundle|All Files (*.*)|*.*')
    if ($openDialog.ShowDialog() -ne $true) { return }

    try {
        $rawJson = Get-Content -LiteralPath $openDialog.FileName -Raw -Encoding UTF8 | ConvertFrom-Json
        if (-not $rawJson.packages) { throw (T 'The selected JSON file does not contain a valid ''packages'' array.') }

        # Validate every entry BEFORE touching the current list
        $parsed  = New-Object System.Collections.Generic.List[object]
        $skipped = New-Object System.Collections.Generic.List[string]
        foreach ($pkg in @($rawJson.packages)) {
            $pkgId = [string]$pkg.Id
            $pkgManager = if ($pkg.ManagerName) { ([string]$pkg.ManagerName).ToLowerInvariant() } else { "winget" }
            if (-not (Test-PackageIdSafe $pkgId)) {
                $skipped.Add($(if ([string]::IsNullOrWhiteSpace($pkgId)) { (T '<missing Id>') } else { $pkgId }))
                continue
            }
            if (@('winget', 'pip', 'choco', 'chocolatey', 'scoop') -notcontains $pkgManager) {
                $skipped.Add((T '{0} (manager ''{1}'' is not supported)' $pkgId $($pkg.ManagerName)))
                continue
            }
            $parsed.Add([PSCustomObject]@{
                Id      = $pkgId
                Name    = [string]$pkg.Name
                Manager = $pkgManager
                Source  = $(if ($pkg.Source) { [string]$pkg.Source } else { $pkgManager })
            })
        }
        if ($parsed.Count -eq 0) { throw (T 'No package in the file can be used ({0} skipped).' $($skipped.Count)) }

        $modeChoice = Show-Message -Text (T 'Found {0} usable package(s) in the file ({1} skipped).\n\n- Yes: REPLACE the current list and tick the imported apps.\n- No: ADD new packages to the current list and tick them.\n- Cancel: do nothing.' $($parsed.Count) $($skipped.Count)) -Title (T 'Import Mode') -Buttons YesNoCancel -Icon Question
        if ($modeChoice -eq [System.Windows.MessageBoxResult]::Cancel) { return }

        if ($modeChoice -eq [System.Windows.MessageBoxResult]::Yes) { $Apps.Clear() }

        $existingIds = @{}
        foreach ($existing in $Apps) { $existingIds[$existing.Id.ToLowerInvariant()] = $existing }
        foreach ($p in $parsed) {
            $key = $p.Id.ToLowerInvariant()
            if ($existingIds.ContainsKey($key)) { $existingIds[$key].IsSelected = $true; continue }
            $newApp = New-AppViewModel -Id $p.Id -Name $p.Name -Manager $p.Manager -Source $p.Source -IsSelected $true -Lookup $CatalogLookup
            $Apps.Add($newApp)
            $existingIds[$key] = $newApp   # also handles duplicate IDs inside the same file
        }

        Refresh-FilterDropdowns
        $CollectionView.Refresh()
        Update-Status
        Start-InstalledAppsScan

        if ($skipped.Count -gt 0) {
            $preview = ($skipped | Select-Object -First 12) -join "`n"
            Show-Message -Text (T '{0} package(s) were skipped (Id missing, characters that are not allowed, or a package manager this tool does not use):\n\n{1}' $($skipped.Count) $preview) -Title (T 'Some Packages Skipped') -Icon Warning | Out-Null
        }
    }
    catch {
        Show-Message -Text (T 'Failed to import the file:\n{0}' $($_.Exception.Message)) -Title (T 'Import Error') -Icon Error | Out-Null
    }
})

$BtnExport.Add_Click({
    $selectedApps = @($Apps | Where-Object { $_.IsSelected })
    if ($selectedApps.Count -eq 0) { return }

    $saveDialog = New-Object Microsoft.Win32.SaveFileDialog
    $saveDialog.Title    = (T 'Export Ticked Applications ({0} apps)' $($selectedApps.Count))
    $saveDialog.Filter   = (T 'UniGetUI Export JSON (*.json)|*.json|Standalone Install Script (*.ps1)|*.ps1')
    $saveDialog.FileName = "Selected-Apps-$(Get-Date -Format 'yyyyMMdd')"
    if ($saveDialog.ShowDialog() -ne $true) { return }

    $filePath = $saveDialog.FileName
    $ext = [System.IO.Path]::GetExtension($filePath).ToLowerInvariant()
    try {
        if ($ext -eq ".json") {
            $pkgList = New-Object System.Collections.Generic.List[object]
            foreach ($app in $selectedApps) {
                $pkgList.Add([ordered]@{
                    Id          = $app.Id
                    Name        = $app.Name
                    Version     = $(if ($app.InstalledVersion) { $app.InstalledVersion } else { $app.PinVersion })
                    Source      = $app.Source
                    ManagerName = $app.Manager
                })
            }
            $exportObject = [ordered]@{ export_version = 3; packages = $pkgList.ToArray() }
            $exportObject | ConvertTo-Json -Depth 5 | Out-File -FilePath $filePath -Encoding UTF8
        }
        elseif ($ext -eq ".ps1") {
            if (-not (Confirm-PaidApps -SelectedApps $selectedApps -Action (T 'export them'))) { return }
            Get-InstallScriptContent -SelectedList $selectedApps -Silent | Out-File -FilePath $filePath -Encoding UTF8
        }
        Show-Message -Text (T 'Exported {0} application(s) to:\n{1}' $($selectedApps.Count) $filePath) -Title (T 'Export Complete') | Out-Null
    }
    catch {
        Show-Message -Text (T 'Export failed:\n{0}' $($_.Exception.Message)) -Title (T 'Export Error') -Icon Error | Out-Null
    }
})

$BtnInstall.Add_Click({
    $selectedApps = @($Apps | Where-Object { $_.IsSelected })
    if ($selectedApps.Count -eq 0) { return }

    $runAsAdmin = [bool]$ChkRunAsAdmin.IsChecked -and -not $IsElevated
    $mode = if ($runAsAdmin -or $IsElevated) { (T 'as administrator') } else { (T 'as {0}' $env:USERNAME) }
    $chocoTicked = @($selectedApps | Where-Object { $_.ManagerLabel -eq 'Chocolatey' }).Count
    $scoopTicked = @($selectedApps | Where-Object { $_.ManagerLabel -eq 'Scoop' }).Count

    $confirmText = (T 'Install {0} app(s) in a new PowerShell window, {1}?' $($selectedApps.Count) ${mode})
    if ($chocoTicked -gt 0) {
        $confirmText += ("`n`n" + (T '- {0} app(s) use Chocolatey. They install together in one administrator window' $chocoTicked))
        if (-not (Test-ChocoAvailable)) { $confirmText += (T ', after Chocolatey itself is installed') }
        $confirmText += "."
    }
    if ($scoopTicked -gt 0) {
        $scoopUser = if ($runAsAdmin -or $IsElevated) { (T 'the administrator account') } else { $env:USERNAME }
        $confirmText += ("`n`n" + (T '- {0} app(s) use Scoop and install for {1}' $scoopTicked $scoopUser))
        if (-not (Test-ScoopAvailable)) { $confirmText += (T ', after Scoop itself is installed') }
        $confirmText += "."
    }
    $confirm = Show-Message -Text $confirmText -Title (T 'Confirm Installation') -Buttons YesNo -Icon Question
    if ($confirm -ne [System.Windows.MessageBoxResult]::Yes) { return }
    if (-not (Confirm-PaidApps -SelectedApps $selectedApps -Action (T 'install them'))) { return }

    $tempScript = Join-Path $env:TEMP ("Run-BatchInstall_{0}.ps1" -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
    Get-InstallScriptContent -SelectedList $selectedApps | Out-File -FilePath $tempScript -Encoding UTF8

    $psArgs = @('-NoProfile', '-NoExit', '-ExecutionPolicy', 'Bypass', '-File', "`"$tempScript`"")
    try {
        if ($runAsAdmin) { Start-Process powershell.exe -ArgumentList $psArgs -Verb RunAs -ErrorAction Stop }
        else { Start-Process powershell.exe -ArgumentList $psArgs -ErrorAction Stop }
    }
    catch {
        # Most often: the admin prompt was cancelled
        Show-Message -Text (T 'The install window did not start:\n{0}' $($_.Exception.Message)) -Title (T 'Install Not Started') -Icon Warning | Out-Null
    }
})

