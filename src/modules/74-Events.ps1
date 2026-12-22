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

if ($BtnExpandGroups) { $BtnExpandGroups.Add_Click({ [BatchInstallerV22.AppGroup]::SetAllExpanded($true) }) }
if ($BtnCollapseGroups) { $BtnCollapseGroups.Add_Click({ [BatchInstallerV22.AppGroup]::SetAllExpanded($false) }) }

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

$BtnAbout.Add_Click({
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
    $tickedCount    = @($Apps | Where-Object { $_.IsSelected }).Count
    $elevation      = if ($IsElevated) { "Administrator" } else { "Standard user" }

    $aboutText = @"
$ScriptName
Version: $ScriptVersion ($ScriptReleaseDate)
Runtime: PowerShell $($PSVersionTable.PSVersion.ToString()) (WPF), $elevation

Package managers:
- winget: $wingetStatus
- Chocolatey: $chocoStatus
- Scoop: $scoopStatus

Catalog:
- Source: $CatalogLabel
- $($Apps.Count) apps across $groupCount groups
- $installedCount installed on this PC, $tickedCount ticked

What it does:
- Shows which apps are installed, with versions (winget, pip, Chocolatey, Scoop)
- Installs winget, Chocolatey and Scoop when you press their Install button,
  or by itself when a ticked app needs them
- Presets and the app list come from catalog.json
- Frees space taken by package caches, project folders, Docker, WSL and editors
- Backs up and restores Local Group Policy with Microsoft's LGPO.exe
- Imports UniGetUI lists and exports .json lists or standalone .ps1 install scripts

Keyboard: Ctrl+F search, Esc clear search, Space or double-click to tick a row.
"@
    Show-Message -Text $aboutText -Title "About $ScriptName" | Out-Null
})

$BtnImport.Add_Click({
    $openDialog = New-Object Microsoft.Win32.OpenFileDialog
    $openDialog.Title  = "Select UniGetUI JSON Export File"
    $openDialog.Filter = "UniGetUI lists (*.json;*.ubundle)|*.json;*.ubundle|All Files (*.*)|*.*"
    if ($openDialog.ShowDialog() -ne $true) { return }

    try {
        $rawJson = Get-Content -LiteralPath $openDialog.FileName -Raw -Encoding UTF8 | ConvertFrom-Json
        if (-not $rawJson.packages) { throw "The selected JSON file does not contain a valid 'packages' array." }

        # Validate every entry BEFORE touching the current list
        $parsed  = New-Object System.Collections.Generic.List[object]
        $skipped = New-Object System.Collections.Generic.List[string]
        foreach ($pkg in @($rawJson.packages)) {
            $pkgId = [string]$pkg.Id
            $pkgManager = if ($pkg.ManagerName) { ([string]$pkg.ManagerName).ToLowerInvariant() } else { "winget" }
            if (-not (Test-PackageIdSafe $pkgId)) {
                $skipped.Add($(if ([string]::IsNullOrWhiteSpace($pkgId)) { "<missing Id>" } else { $pkgId }))
                continue
            }
            if (@('winget', 'pip', 'choco', 'chocolatey', 'scoop') -notcontains $pkgManager) {
                $skipped.Add("$pkgId (manager '$($pkg.ManagerName)' is not supported)")
                continue
            }
            $parsed.Add([PSCustomObject]@{
                Id      = $pkgId
                Name    = [string]$pkg.Name
                Manager = $pkgManager
                Source  = $(if ($pkg.Source) { [string]$pkg.Source } else { $pkgManager })
            })
        }
        if ($parsed.Count -eq 0) { throw "No package in the file can be used ($($skipped.Count) skipped)." }

        $modeChoice = Show-Message -Text "Found $($parsed.Count) usable package(s) in the file ($($skipped.Count) skipped).`n`n- Yes: REPLACE the current list and tick the imported apps.`n- No: ADD new packages to the current list and tick them.`n- Cancel: do nothing." -Title "Import Mode" -Buttons YesNoCancel -Icon Question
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
            Show-Message -Text "$($skipped.Count) package(s) were skipped (Id missing, characters that are not allowed, or a package manager this tool does not use):`n`n$preview" -Title "Some Packages Skipped" -Icon Warning | Out-Null
        }
    }
    catch {
        Show-Message -Text "Failed to import the file:`n$($_.Exception.Message)" -Title "Import Error" -Icon Error | Out-Null
    }
})

$BtnExport.Add_Click({
    $selectedApps = @($Apps | Where-Object { $_.IsSelected })
    if ($selectedApps.Count -eq 0) { return }

    $saveDialog = New-Object Microsoft.Win32.SaveFileDialog
    $saveDialog.Title    = "Export Ticked Applications ($($selectedApps.Count) apps)"
    $saveDialog.Filter   = "UniGetUI Export JSON (*.json)|*.json|Standalone Install Script (*.ps1)|*.ps1"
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
            if (-not (Confirm-PaidApps -SelectedApps $selectedApps -Action "export them")) { return }
            Get-InstallScriptContent -SelectedList $selectedApps -Silent | Out-File -FilePath $filePath -Encoding UTF8
        }
        Show-Message -Text "Exported $($selectedApps.Count) application(s) to:`n$filePath" -Title "Export Complete" | Out-Null
    }
    catch {
        Show-Message -Text "Export failed:`n$($_.Exception.Message)" -Title "Export Error" -Icon Error | Out-Null
    }
})

$BtnInstall.Add_Click({
    $selectedApps = @($Apps | Where-Object { $_.IsSelected })
    if ($selectedApps.Count -eq 0) { return }

    $runAsAdmin = [bool]$ChkRunAsAdmin.IsChecked -and -not $IsElevated
    $mode = if ($runAsAdmin -or $IsElevated) { "as administrator" } else { "as $env:USERNAME" }
    $chocoTicked = @($selectedApps | Where-Object { $_.ManagerLabel -eq 'Chocolatey' }).Count
    $scoopTicked = @($selectedApps | Where-Object { $_.ManagerLabel -eq 'Scoop' }).Count

    $confirmText = "Install $($selectedApps.Count) app(s) in a new PowerShell window, ${mode}?"
    if ($chocoTicked -gt 0) {
        $confirmText += "`n`n- $chocoTicked app(s) use Chocolatey. They install together in one administrator window"
        if (-not (Test-ChocoAvailable)) { $confirmText += ", after Chocolatey itself is installed" }
        $confirmText += "."
    }
    if ($scoopTicked -gt 0) {
        $scoopUser = if ($runAsAdmin -or $IsElevated) { "the administrator account" } else { $env:USERNAME }
        $confirmText += "`n`n- $scoopTicked app(s) use Scoop and install for $scoopUser"
        if (-not (Test-ScoopAvailable)) { $confirmText += ", after Scoop itself is installed" }
        $confirmText += "."
    }
    $confirm = Show-Message -Text $confirmText -Title "Confirm Installation" -Buttons YesNo -Icon Question
    if ($confirm -ne [System.Windows.MessageBoxResult]::Yes) { return }
    if (-not (Confirm-PaidApps -SelectedApps $selectedApps -Action "install them")) { return }

    $tempScript = Join-Path $env:TEMP ("Run-BatchInstall_{0}.ps1" -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
    Get-InstallScriptContent -SelectedList $selectedApps | Out-File -FilePath $tempScript -Encoding UTF8

    $psArgs = @('-NoProfile', '-NoExit', '-ExecutionPolicy', 'Bypass', '-File', "`"$tempScript`"")
    try {
        if ($runAsAdmin) { Start-Process powershell.exe -ArgumentList $psArgs -Verb RunAs -ErrorAction Stop }
        else { Start-Process powershell.exe -ArgumentList $psArgs -ErrorAction Stop }
    }
    catch {
        # Most often: the admin prompt was cancelled
        Show-Message -Text "The install window did not start:`n$($_.Exception.Message)" -Title "Install Not Started" -Icon Warning | Out-Null
    }
})

