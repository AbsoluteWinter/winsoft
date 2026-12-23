# ==============================================================================
# HELPERS
# ==============================================================================
function Refresh-FilterDropdowns {
    $prevGroup  = $CmbGroup.SelectedItem
    $prevTag    = $CmbTag.SelectedItem
    $prevSource = $CmbSource.SelectedItem

    $groups  = @((T 'All groups')) + @($Apps | ForEach-Object { $_.Group } | Select-Object -Unique | Sort-Object)
    $tags    = @((T 'All tags')) + @($Apps | ForEach-Object { $_.Tags } | Select-Object -Unique | Sort-Object)
    $sources = @((T 'All sources')) + @($Apps | ForEach-Object { $_.ManagerLabel } | Select-Object -Unique | Sort-Object)

    $CmbGroup.ItemsSource = $groups
    $CmbGroup.SelectedItem = if ($groups -contains $prevGroup) { $prevGroup } else { $groups[0] }

    $CmbTag.ItemsSource = $tags
    $CmbTag.SelectedItem = if ($tags -contains $prevTag) { $prevTag } else { $tags[0] }

    $CmbSource.ItemsSource = $sources
    $CmbSource.SelectedItem = if ($sources -contains $prevSource) { $prevSource } else { $sources[0] }
}

function Set-AppSort {
    <#
    .SYNOPSIS
    Sort the app list inside its groups. The groups themselves always stay in A-Z order.

    .PARAMETER Property
    AppItem property to sort by, for example Name or InstallStatus.

    .PARAMETER Direction
    Ascending or Descending.
    #>
    param(
        [string]$Property = 'Name',
        [System.ComponentModel.ListSortDirection]$Direction = [System.ComponentModel.ListSortDirection]::Ascending
    )
    $ascending = [System.ComponentModel.ListSortDirection]::Ascending
    $deferral = $CollectionView.DeferRefresh()
    try {
        $CollectionView.SortDescriptions.Clear()
        $CollectionView.SortDescriptions.Add((New-Object System.ComponentModel.SortDescription 'Group', $ascending))
        $CollectionView.SortDescriptions.Add((New-Object System.ComponentModel.SortDescription $Property, $Direction))
        if ($Property -ne 'Name') { $CollectionView.SortDescriptions.Add((New-Object System.ComponentModel.SortDescription 'Name', $ascending)) }
    }
    finally { $deferral.Dispose() }
}

# The list is grouped by catalog group; every group starts open
$CollectionView = [System.Windows.Data.CollectionViewSource]::GetDefaultView($Apps)
$CollectionView.GroupDescriptions.Add((New-Object System.Windows.Data.PropertyGroupDescription 'Group'))
Set-AppSort
[BatchInstallerV23.AppGroup]::SetAllExpanded($true)
$GridApps.ItemsSource = $CollectionView

# Shared state for event handlers (no $Script: scope, which is the global scope under iex).
# Local variables in handlers must never reuse these names: PowerShell names ignore case.
$State = @{
    UpdatingHeader  = $false
    ScanRunspace    = $null
    ScanAsyncResult = $null
    LastScan        = $null
    SetupName       = $null
    SetupProcess    = $null
    SetupFile       = $null
    Reopen          = $false
}

function Update-Status {
    $visible        = @($CollectionView)
    $visibleSel     = @($visible | Where-Object { $_.IsSelected }).Count
    $ticked         = @($Apps | Where-Object { $_.IsSelected })
    $installedCount = @($Apps | Where-Object { $_.InstallStatus -eq "Installed" }).Count

    $TxtStatus.Text = (T 'Showing {0} of {1} apps  |  {2} installed  |  {3} ticked' $($visible.Count) $($Apps.Count) $installedCount $($ticked.Count))
    $BtnInstall.Content = if ($ticked.Count -eq 1) { (T 'Install 1 app') } else { (T 'Install {0} apps' $($ticked.Count)) }
    $BtnInstall.IsEnabled = ($ticked.Count -gt 0)
    $BtnExport.IsEnabled  = ($ticked.Count -gt 0)
    $PanelEmpty.Visibility = if ($visible.Count -eq 0) { 'Visible' } else { 'Collapsed' }

    # Second footer line: what the ticked apps need, or a tip
    $chocoCount = @($ticked | Where-Object { $_.ManagerLabel -eq 'Chocolatey' }).Count
    $scoopCount = @($ticked | Where-Object { $_.ManagerLabel -eq 'Scoop' }).Count
    $paidCount  = @($ticked | Where-Object { $_.IsPaid }).Count
    $hintParts = New-Object System.Collections.Generic.List[string]
    if ($chocoCount -gt 0) { $hintParts.Add((T '{0} Chocolatey app(s) need one admin prompt' $chocoCount)) }
    if ($scoopCount -gt 0) { $hintParts.Add((T '{0} Scoop app(s) install for {1}' $scoopCount $env:USERNAME)) }
    if ($paidCount -gt 0)  { $hintParts.Add((T '{0} app(s) need a license' $paidCount)) }
    $TxtSelectionHint.Text = if ($hintParts.Count -gt 0) { ($hintParts -join '  |  ') }
                             else { (T 'Tip: double-click a row or press Space to tick it. Ctrl+F jumps to search.') }

    # Group headers: how many of the shown apps are ticked, and the state of their tick box
    foreach ($viewGroup in @($CollectionView.Groups)) {
        if ($null -eq $viewGroup -or $viewGroup.ItemCount -eq 0) { continue }
        $groupTicked = 0
        foreach ($groupApp in $viewGroup.Items) { if ($groupApp.IsSelected) { $groupTicked++ } }
        $viewGroup.Items[0].GroupState.SetCounts($viewGroup.ItemCount, $groupTicked)
    }

    # Keep the header checkbox in sync: all, none, or some of the visible rows
    if (-not $ChkHeaderSelect) { return }
    $State.UpdatingHeader = $true
    if ($visible.Count -gt 0 -and $visibleSel -eq $visible.Count) { $ChkHeaderSelect.IsChecked = $true }
    elseif ($visibleSel -eq 0) { $ChkHeaderSelect.IsChecked = $false }
    else { $ChkHeaderSelect.IsChecked = $null }
    $State.UpdatingHeader = $false
}

function Confirm-PaidApps {
    # Returns $true when it is fine to continue
    param([array]$SelectedApps, [string]$Action)
    $paid = @($SelectedApps | Where-Object { $_.IsPaid })
    if ($paid.Count -eq 0) { return $true }
    $names = ($paid | ForEach-Object { "- $($_.Name)" }) -join "`n"
    $answer = Show-Message -Text (T 'These apps need a license (paid or trial software):\n\n{0}\n\nMake sure this PC is covered before you {1}. Continue?' $names $Action) -Title (T 'License Check') -Buttons YesNo -Icon Warning
    return ($answer -eq [System.Windows.MessageBoxResult]::Yes)
}

# --- Package manager chips ----------------------------------------------------
function Set-ManagerChip {
    param($Dot, $StateText, $SetupButton, [bool]$Ready, [bool]$Busy, [string]$Version)
    $conv = New-Object System.Windows.Media.BrushConverter
    if ($Busy) {
        $Dot.Fill = $conv.ConvertFromString('#F59E0B')
        $StateText.Text = (T 'Installing...')
        $SetupButton.Visibility = 'Collapsed'
    }
    elseif ($Ready) {
        $Dot.Fill = $conv.ConvertFromString('#16A34A')
        $StateText.Text = if ($Version) { (T 'Ready ({0})' $Version) } else { (T 'Ready') }
        $SetupButton.Visibility = 'Collapsed'
    }
    else {
        $Dot.Fill = $conv.ConvertFromString('#9CA3AF')
        $StateText.Text = (T 'Not installed')
        $SetupButton.Visibility = 'Visible'
        $SetupButton.IsEnabled = ($null -eq $State.SetupProcess)
    }
}

function Update-ManagerChips {
    $scan = $State.LastScan
    $wingetVer = if ($scan -and $scan.WingetVersion) { [string]$scan.WingetVersion } else { '' }
    $chocoVer  = if ($scan -and $scan.ChocoVersion)  { 'v' + [string]$scan.ChocoVersion } else { '' }
    $scoopVer  = if ($scan -and $scan.ScoopVersion)  { 'v' + [string]$scan.ScoopVersion } else { '' }
    Set-ManagerChip -Dot $DotWinget -StateText $TxtWingetState -SetupButton $BtnSetupWinget `
        -Ready (Test-WingetAvailable) -Busy ($State.SetupName -eq 'winget') -Version $wingetVer
    Set-ManagerChip -Dot $DotChoco -StateText $TxtChocoState -SetupButton $BtnSetupChoco `
        -Ready (Test-ChocoAvailable) -Busy ($State.SetupName -eq 'choco') -Version $chocoVer
    Set-ManagerChip -Dot $DotScoop -StateText $TxtScoopState -SetupButton $BtnSetupScoop `
        -Ready (Test-ScoopAvailable) -Busy ($State.SetupName -eq 'scoop') -Version $scoopVer
}

function Add-ManagerPaths {
    # Let this window (and its next scan) find package managers installed a moment ago
    $paths = @(
        (Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps'),
        (Join-Path (Get-ChocoRoot) 'bin'),
        (Join-Path (Get-ScoopRoot) 'shims')
    )
    foreach ($p in $paths) {
        if ((Test-Path -LiteralPath $p) -and (($env:PATH -split ';') -notcontains $p)) { $env:PATH += ";$p" }
    }
    $chocoMachine = [Environment]::GetEnvironmentVariable('ChocolateyInstall', 'Machine')
    if ($chocoMachine) { $env:ChocolateyInstall = $chocoMachine }
}

function Start-ManagerSetup {
    <#
    .SYNOPSIS
    Install winget, Chocolatey or Scoop in a separate PowerShell window. Does not block the GUI.
    #>
    param([ValidateSet('winget', 'choco', 'scoop')][string]$Which)

    if ($State.SetupProcess) {
        Show-Message -Text (T 'Another package manager is being installed. Please wait until that window closes.') -Title (T 'Setup In Progress') | Out-Null
        return
    }

    switch ($Which) {
        'winget' {
            $question = (T 'Install winget (App Installer) for {0}?\n\nA PowerShell window downloads it from Microsoft and installs it.' ${env:USERNAME})
            $code = "$BootstrapWingetCode`r`n`$ok = Ensure-WingetInstalled"
            $elevate = $false
        }
        'choco' {
            $question = (T 'Install Chocolatey on this PC?\n\nA new administrator PowerShell window runs Chocolatey''s official installer from community.chocolatey.org. Windows asks for admin rights first.')
            $code = "$BootstrapChocoCode`r`n`$ok = Ensure-ChocoInstalled"
            $elevate = -not $IsElevated
        }
        'scoop' {
            $question = (T 'Install Scoop for {0}?\n\nA PowerShell window runs Scoop''s official installer from get.scoop.sh. If this user''s PowerShell execution policy blocks scripts, it is set to RemoteSigned for this user only, as Scoop requires.' ${env:USERNAME})
            if ($IsElevated) {
                $question += ("`n`n" + (T 'This window runs as administrator, so Scoop is installed with -RunAsAdmin into the profile of the account that approved it. Scoop recommends a normal (not elevated) window instead.'))
            }
            $code = "$BootstrapScoopCode`r`n`$ok = Ensure-ScoopInstalled"
            $elevate = $false
        }
    }
    $answer = Show-Message -Text $question -Title (T 'Install package manager') -Buttons YesNo -Icon Question
    if ($answer -ne [System.Windows.MessageBoxResult]::Yes) { return }

    # Close by itself when it worked; stay open on errors so they can be read
    $code += "`r`nif (`$ok) { Write-Host (T 'Done. This window closes in 5 seconds.') -ForegroundColor Green; Start-Sleep -Seconds 5 }"
    $code += "`r`nelse { Read-Host (T 'Setup did not finish. Press Enter to close this window') }"
    $code = (Get-TextCode $code) + $code
    $setupFile = Join-Path $env:TEMP ("BatchInstaller_setup_{0}_{1}.ps1" -f $Which, [guid]::NewGuid().ToString('N'))
    Set-Content -LiteralPath $setupFile -Value $code -Encoding UTF8

    $psArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$setupFile`"")
    try {
        $proc = if ($elevate) { Start-Process powershell.exe -ArgumentList $psArgs -Verb RunAs -PassThru -ErrorAction Stop }
                else { Start-Process powershell.exe -ArgumentList $psArgs -PassThru -ErrorAction Stop }
    }
    catch {
        Remove-Item -LiteralPath $setupFile -Force -ErrorAction SilentlyContinue
        Show-Message -Text (T 'The setup window did not start:\n{0}' $($_.Exception.Message)) -Title (T 'Setup Not Started') -Icon Warning | Out-Null
        return
    }

    $State.SetupName    = $Which
    $State.SetupProcess = $proc
    $State.SetupFile    = $setupFile
    Update-ManagerChips

    # Poll once a second; when the window closes, refresh the chips and the install status
    $setupTimer = New-Object System.Windows.Threading.DispatcherTimer
    $setupTimer.Interval = [TimeSpan]::FromSeconds(1)
    $setupTimer.Add_Tick({
        $setupDone = $true
        try { if ($State.SetupProcess) { $setupDone = $State.SetupProcess.HasExited } } catch {}
        if (-not $setupDone) { return }
        $this.Stop()
        Remove-Item -LiteralPath $State.SetupFile -Force -ErrorAction SilentlyContinue
        $State.SetupName    = $null
        $State.SetupProcess = $null
        $State.SetupFile    = $null
        Add-ManagerPaths
        Update-ManagerChips
        Start-InstalledAppsScan
    })
    $setupTimer.Start()
}

# --- Background scan of installed packages ------------------------------------

function Start-InstalledAppsScan {
    if ($State.ScanRunspace -and -not $State.ScanAsyncResult.IsCompleted) { return }

    $BtnRefreshInstalled.IsEnabled = $false
    $BtnRefreshInstalled.Content = (T 'Checking...')
    foreach ($app in $Apps) {
        $app.InstallStatus = "Checking..."
        $app.StatusColor   = "#6B7280"
    }

    $ps = [PowerShell]::Create()
    [void]$ps.AddScript($InstalledScanScript.ToString())
    [void]$ps.AddArgument((Join-Path $env:LOCALAPPDATA "Microsoft\WindowsApps"))

    $State.ScanRunspace    = $ps
    $State.ScanAsyncResult = $ps.BeginInvoke()

    $timer = New-Object System.Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds(250)
    $timer.Add_Tick({
        if (-not $State.ScanAsyncResult.IsCompleted) { return }
        $this.Stop()

        $scan = $null
        try { $scan = $State.ScanRunspace.EndInvoke($State.ScanAsyncResult) | Select-Object -First 1 } catch {}
        finally {
            $State.ScanRunspace.Dispose()
            $State.ScanRunspace = $null
        }
        $State.LastScan = $scan

        foreach ($app in $Apps) {
            $installState = Resolve-InstallState -App $app -Scan $scan
            $app.InstallStatus    = $installState.Status
            $app.StatusColor      = $installState.Color
            $app.InstalledVersion = $installState.Version
        }

        $BtnRefreshInstalled.IsEnabled = $true
        $BtnRefreshInstalled.Content = (T 'Refresh status')
        $CollectionView.Refresh()   # the status filter depends on the new values
        Update-Status
        Update-ManagerChips
    })
    $timer.Start()
}

# --- Presets ------------------------------------------------------------------
function Invoke-PresetSelection {
    param([string]$PresetKey)

    if (-not $PresetProfiles.Contains($PresetKey)) { return }
    $preset = $PresetProfiles[$PresetKey]

    $skipInstalled = [bool]$ChkSkipInstalledPreset.IsChecked
    if ($skipInstalled -and @($Apps | Where-Object { $_.InstallStatus -eq "Checking..." }).Count -gt 0) {
        Show-Message -Text (T 'Still checking which apps are installed. Please try the preset again when the check finishes.') -Title (T 'Check In Progress') | Out-Null
        return
    }

    $lookupSet = @{}
    foreach ($id in $preset.Ids) { $lookupSet[$id.ToLowerInvariant()] = $true }

    # Clear filters so the ticked apps are visible
    Reset-Filters

    $matchedCount = 0
    $skippedCount = 0
    foreach ($app in $Apps) {
        if ($lookupSet.ContainsKey($app.Id.ToLowerInvariant())) {
            if ($skipInstalled -and $app.InstallStatus -eq "Installed") { $app.IsSelected = $false; $skippedCount++ }
            else { $app.IsSelected = $true; $matchedCount++ }
        }
        else { $app.IsSelected = $false }
    }

    # Show the preset's apps on top: tick "Ticked only" so the list is short
    if ($matchedCount -gt 0) { $ChkSelectedOnly.IsChecked = $true }
    $CollectionView.Refresh()
    Update-Status

    if ($matchedCount -eq 0 -and $skippedCount -gt 0) {
        Show-Message -Text (T 'All {0} application(s) in the ''{1}'' preset are already installed on this PC.' $skippedCount $(T $preset.Label)) -Title (T 'Preset Already Installed') | Out-Null
    }
}

$chipStyle = $Window.FindResource('BtnChip')
foreach ($preset in $PresetProfiles.Values) {
    $btn = New-Object System.Windows.Controls.Button
    $btn.Style   = $chipStyle
    $btn.Content = "$(T $preset.Label)  ($($preset.Ids.Count))"
    $btn.Tag     = $preset.Key
    $btn.ToolTip = (T 'Tick the {0} app(s) in this preset (replaces your current ticks)' $($preset.Ids.Count))
    # $this is the clicked button, so no loop variable is captured
    $btn.Add_Click({ Invoke-PresetSelection -PresetKey ([string]$this.Tag) })
    [void]$PresetPanel.Children.Add($btn)
}

# --- Filter -------------------------------------------------------------------
$CollectionView.Filter = {
    param($item)
    $searchText     = $TxtSearch.Text.Trim().ToLowerInvariant()
    $selectedGroup  = [string]$CmbGroup.SelectedItem
    $selectedTag    = [string]$CmbTag.SelectedItem
    $selectedStatus = [string]$CmbStatus.SelectedItem
    $selectedSource = [string]$CmbSource.SelectedItem

    if ($ChkSelectedOnly.IsChecked -and -not $item.IsSelected) { return $false }
    if ($CmbGroup.SelectedIndex -gt 0 -and $item.Group -ne $selectedGroup) { return $false }
    if ($CmbTag.SelectedIndex -gt 0 -and ($item.Tags -notcontains $selectedTag)) { return $false }
    if ($CmbStatus.SelectedIndex -gt 0 -and $item.StatusText -ne $selectedStatus) { return $false }
    if ($CmbSource.SelectedIndex -gt 0 -and $item.ManagerLabel -ne $selectedSource) { return $false }

    if ($searchText) {
        $hit = ([string]$item.Name).ToLowerInvariant().Contains($searchText) -or
               ([string]$item.Id).ToLowerInvariant().Contains($searchText) -or
               ([string]$item.Group).ToLowerInvariant().Contains($searchText) -or
               ([string]$item.TagsDisplay).ToLowerInvariant().Contains($searchText)
        if (-not $hit) { return $false }
    }
    return $true
}

function Reset-Filters {
    $SearchTimer.Stop()
    $TxtSearch.Text = ""
    $CmbGroup.SelectedIndex = 0
    $CmbTag.SelectedIndex = 0
    $CmbStatus.SelectedIndex = 0
    $CmbSource.SelectedIndex = 0
    $ChkSelectedOnly.IsChecked = $false
    $CollectionView.Refresh()
    Update-Status
}

function Switch-CurrentRow {
    # Tick or untick the row that has focus in the grid
    $current = $GridApps.SelectedItem
    if ($null -eq $current) { return }
    $current.IsSelected = -not $current.IsSelected
    Update-Status
}

function Get-VisualAncestor {
    # Walk up from a clicked element to the first parent of a given WPF type
    param($Start, [type]$Type)
    $node = $Start
    while ($node -and -not ($node -is $Type)) {
        if ($node -is [System.Windows.Media.Visual] -or $node -is [System.Windows.Media.Media3D.Visual3D]) {
            $node = [System.Windows.Media.VisualTreeHelper]::GetParent($node)
        }
        else { $node = [System.Windows.LogicalTreeHelper]::GetParent($node) }
    }
    return $node
}

