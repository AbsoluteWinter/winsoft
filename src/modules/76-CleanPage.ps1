# ==============================================================================
# PAGE: Free up space
# ==============================================================================

$CleanItems = New-Object System.Collections.ObjectModel.ObservableCollection[object]
$CleanView  = [System.Windows.Data.CollectionViewSource]::GetDefaultView($CleanItems)
$GridClean.ItemsSource = $CleanView
$CleanState = @{ Job = $null; Busy = ''; Category = ''; Scanned = $false }

function Get-ProjectFolders {
    if ($null -eq $Settings.ProjectFolders) { return Get-DefaultProjectFolders }
    return $Settings.ProjectFolders
}

function Format-Bytes {
    param([long]$Bytes)
    foreach ($u in @(@(1TB, 'TB'), @(1GB, 'GB'), @(1MB, 'MB'))) {
        if ($Bytes -ge $u[0]) { return ('{0:N1} {1}' -f ($Bytes / $u[0]), $u[1]) }
    }
    return ('{0:N0} KB' -f ($Bytes / 1KB))
}

function Update-DriveText {
    $drives = foreach ($d in [IO.DriveInfo]::GetDrives()) {
        if ($d.DriveType -eq [IO.DriveType]::Fixed -and $d.IsReady) { "$($d.Name.TrimEnd('\')) $(Format-Bytes $d.AvailableFreeSpace) free of $(Format-Bytes $d.TotalSize)" }
    }
    $TxtDrives.Text = $drives -join '     '
}

function Update-CleanStatus {
    Update-DriveText
    $busy = [bool]$CleanState.Busy
    $BtnCleanScan.IsEnabled = $true
    $BtnCleanScan.Content = if ($busy) { 'Stop' } elseif ($CleanState.Scanned) { 'Scan again' } else { 'Scan this PC' }
    # One primary button at a time: Scan before the first scan, Clean after it
    $BtnCleanScan.Style = $Window.FindResource($(if ($busy -or $CleanState.Scanned) { 'Btn' } else { 'BtnPrimary' }))
    $GridClean.IsEnabled = -not $busy

    $open   = @($CleanItems | Where-Object { -not $_.HasResult })
    $ticked = @($open | Where-Object { $_.IsSelected })
    $known  = [long]0; foreach ($i in $ticked) { if ($i.SizeKnown) { $known += $i.Size } }
    $sum    = [long]0; foreach ($i in $open) { if ($i.SizeKnown) { $sum += $i.Size } }
    $extra  = @($ticked | Where-Object { -not $_.SizeKnown }).Count

    $BtnClean.IsEnabled = (-not $busy -and $ticked.Count -gt 0)
    $BtnClean.Content = if ($ticked.Count -eq 0) { 'Clean' } elseif ($known -gt 0) { "Clean $(Format-Bytes $known)" } else { "Clean $($ticked.Count) item(s)" }
    $BtnCleanSuggested.IsEnabled = (-not $busy -and $open.Count -gt 0)
    $BtnCleanNone.IsEnabled = (-not $busy -and $ticked.Count -gt 0)

    $GridClean.Visibility = if ($CleanItems.Count -gt 0) { 'Visible' } else { 'Collapsed' }
    $PanelCleanEmpty.Visibility = if ($CleanItems.Count -gt 0) { 'Collapsed' } else { 'Visible' }
    $CleanTabs.Visibility = $GridClean.Visibility
    foreach ($tab in @($TabAll, $TabPackages, $TabProjects, $TabDocker, $TabEditors)) {
        $bytes = [long]0; $n = 0
        foreach ($i in $open) { if (-not $tab.Tag -or $i.Category -eq $tab.Tag) { $n++; if ($i.SizeKnown) { $bytes += $i.Size } } }
        $label = if ($tab.Tag) { $tab.Tag } else { 'All' }
        $tab.Content = if ($bytes -gt 0) { "$label  $(Format-Bytes $bytes)" } elseif ($n -gt 0) { "$label  $n" } else { $label }
    }

    if ($busy) { return }
    if ($CleanState.Scanned) {
        $TxtCleanStatus.Text = "Found $(Format-Bytes $sum) in $($open.Count) item(s)  |  $($ticked.Count) ticked"
        if ($extra -gt 0) { $TxtCleanStatus.Text += "  |  $extra with a size known only afterwards" }
    }
    $TxtCleanHint.Text = switch ($Settings.DeleteMode) {
        'smart'     { 'Caches are deleted for good, project folders go to the Recycle Bin. Change this in Settings.' }
        'recycle'   { 'Folders go to the Recycle Bin, which has to be emptied to free the space. Change this in Settings.' }
        'permanent' { 'Everything is deleted for good. Change this in Settings.' }
    }
}

function Start-CleanScan {
    $CleanItems.Clear()
    $progress = if ('WinsoftClean1.CleanProgress' -as [type]) { New-Object WinsoftClean1.CleanProgress } else { $null }
    $CleanState.Job = [hashtable]::Synchronized(@{
        TypeCode = $CleanTypeCode; Progress = $progress; Rules = $CleanRules
        ProjectFolders = [string[]]@(Get-ProjectFolders); MinAgeDays = $Settings.MinAgeDays
    })
    $CleanState.Busy = 'scan'
    $TxtCleanEmptyTitle.Text = 'Scanning...'
    $TxtCleanEmptyText.Text = 'This can take a few minutes when there are many projects. Nothing is changed.'
    $TxtCleanStatus.Text = 'Scanning...'
    Update-CleanStatus

    Start-BackgroundJob -Script $CleanScanScript -Job $CleanState.Job -OnTick {
        if ($CleanState.Job.Progress -and $CleanState.Job.Progress.Text) { $TxtCleanStatus.Text = "Scanning: $($CleanState.Job.Progress.Text)" }
    } -OnDone {
        param($scanResult, $scanError)
        $CleanState.Busy = ''
        $CleanState.Scanned = $true
        if ($scanError) {
            $CleanState.Scanned = $false
            $TxtCleanEmptyTitle.Text = 'The scan did not finish'
            $TxtCleanEmptyText.Text = $scanError
            $TxtCleanStatus.Text = 'Not scanned yet'
            Update-CleanStatus
            return
        }
        foreach ($i in @($scanResult.Items | Sort-Object -Property @{ Expression = 'SizeKnown'; Descending = $true }, @{ Expression = 'Size'; Descending = $true })) { $CleanItems.Add($i) }
        $TxtCleanEmptyTitle.Text = if ($scanResult.Cancelled) { 'Scan stopped' } else { 'Nothing worth cleaning' }
        $TxtCleanEmptyText.Text = if ($scanResult.Cancelled) { 'Scan again to see what can be cleaned.' } else { 'No cache or build folder of 1 MB or more was found. Are your project folders listed in Settings?' }
        Update-CleanStatus
        if ($scanResult.Notes.Count -gt 0) {
            $TxtCleanHint.Text = $scanResult.Notes[0] + $(if ($scanResult.Notes.Count -gt 1) { " (+$($scanResult.Notes.Count - 1) more, point here)" })
            $TxtCleanHint.ToolTip = $scanResult.Notes -join "`n"
        } else { $TxtCleanHint.ToolTip = $null }
    }
}

function Get-ProtectedFolders {
    # Folders that must survive: no cleaned folder may be one of these or contain one of these
    $keep = @($env:USERPROFILE, $env:APPDATA, $env:LOCALAPPDATA, $env:TEMP, $env:PUBLIC)
    foreach ($n in 'Desktop', 'MyDocuments', 'MyPictures', 'MyMusic', 'MyVideos') { $keep += [Environment]::GetFolderPath($n) }
    $keep += Join-Path $env:USERPROFILE 'Downloads'
    $keep += @(Get-ProjectFolders)
    return [string[]]@($keep | Where-Object { $_ })
}

function Start-Clean {
    $ticked = @($CleanItems | Where-Object { $_.IsSelected -and -not $_.HasResult })
    if ($ticked.Count -eq 0) { return }

    $hasDisk = @($ticked | Where-Object { $_.Action -eq 'vhdx' }).Count -gt 0
    if ($hasDisk -and (Get-Process -Name 'Docker Desktop', 'com.docker.backend' -ErrorAction SilentlyContinue)) {
        Show-Message -Text "Docker Desktop is running, so the virtual disks are in use.`n`nClean the Docker items first, then quit Docker Desktop, scan again and compact the disks." -Title "Quit Docker Desktop First" -Icon Warning | Out-Null
        return
    }

    $text = "Clean $($ticked.Count) item(s)?`n`n"
    $text += (($ticked | Select-Object -First 12 | ForEach-Object { "- $($_.Name)  ($($_.SizeText))" }) -join "`n")
    if ($ticked.Count -gt 12) { $text += "`n- and $($ticked.Count - 12) more" }
    $text += "`n`n" + $(switch ($Settings.DeleteMode) {
        'smart'     { 'Caches are deleted for good. Project folders go to the Recycle Bin.' }
        'recycle'   { 'Folders go to the Recycle Bin. Docker and pnpm items are deleted for good.' }
        'permanent' { 'Everything is deleted for good and cannot be restored.' }
    })
    $check = @($ticked | Where-Object { $_.Level -eq 'Check first' -and $_.Action -ne 'vhdx' })
    if ($check.Count -gt 0) { $text += "`n`nMarked `"Check first`", because it may hold something that exists only here:`n" + (($check | Select-Object -First 8 | ForEach-Object { "- $($_.Name)" }) -join "`n") }
    if ($hasDisk) { $text += "`n`nCompacting a virtual disk stops WSL and everything that runs in it. Save your work there first. Windows asks for admin rights." }
    $text += "`n`nClose your editors and running projects first. Folders in use are skipped."
    if ((Show-Message -Text $text -Title "Confirm Cleanup" -Buttons YesNo -Icon Warning) -ne [System.Windows.MessageBoxResult]::Yes) { return }

    $CleanState.Job = [hashtable]::Synchronized(@{
        Progress = New-Object WinsoftClean1.CleanProgress
        Items = $ticked; DeleteMode = $Settings.DeleteMode; CompactWorker = $CompactWorkerCode
        Hwnd = (New-Object System.Windows.Interop.WindowInteropHelper $Window).Handle
        Keep = Get-ProtectedFolders
        System = [string[]]@(@($env:SystemRoot, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramW6432) | Where-Object { $_ })
    })
    $CleanState.Busy = 'clean'
    $TxtCleanStatus.Text = 'Cleaning...'
    $TxtCleanHint.Text = 'Stop finishes the current folder first.'
    Update-CleanStatus

    Start-BackgroundJob -Script $CleanRunScript -Job $CleanState.Job -OnTick {
        if ($CleanState.Job.Progress.Text) { $TxtCleanStatus.Text = "Cleaning: $($CleanState.Job.Progress.Text)" }
    } -OnDone {
        param($runResult, $runError)
        $CleanState.Busy = ''
        if ($runError) {
            Update-CleanStatus
            Show-Message -Text "The cleanup stopped:`n$runError" -Title "Cleanup" -Icon Error | Out-Null
            return
        }
        $problems = New-Object System.Collections.Generic.List[string]
        foreach ($line in $runResult.Report) {
            if ($line.Ok) { $line.Item.Result = $line.Text; [void]$CleanItems.Remove($line.Item) }
            else {
                # Keep the row, unticked, so it can be tried again
                $problems.Add("- $($line.Item.Name): $($line.Text)")
                $line.Item.IsSelected = $false
                if ($line.Item.SizeKnown -and $line.Bytes -gt 0) { $line.Item.Size = [Math]::Max([long]0, $line.Item.Size - $line.Bytes) }
            }
        }
        $CleanView.Refresh()
        Update-CleanStatus
        $cleanedCount = @($runResult.Report | Where-Object { $_.Ok }).Count
        $summary = "Cleaned $cleanedCount item(s), $(Format-Bytes $runResult.Bytes)."
        if ($runResult.Cancelled) { $summary = "Stopped. $summary" }
        $TxtCleanStatus.Text = $summary
        if ($Settings.DeleteMode -ne 'permanent') { $TxtCleanHint.Text = 'Empty the Recycle Bin to free the space of folders that were moved there.' }
        if ($problems.Count -gt 0) {
            Show-Message -Text ("$summary`n`nNot everything could be cleaned:`n" + (($problems | Select-Object -First 15) -join "`n")) -Title "Cleanup Finished" -Icon Warning | Out-Null
        }
    }
}

$CleanView.Filter = {
    param($item)
    return (-not $CleanState.Category -or $item.Category -eq $CleanState.Category)
}
foreach ($tab in @($TabAll, $TabPackages, $TabProjects, $TabDocker, $TabEditors)) {
    $tab.Add_Checked({ $CleanState.Category = [string]$this.Tag; $CleanView.Refresh() })
}

$BtnCleanScan.Add_Click({
    if ($CleanState.Busy) {
        if ($CleanState.Job.Progress) { $CleanState.Job.Progress.Cancel = $true; $BtnCleanScan.IsEnabled = $false; $BtnCleanScan.Content = 'Stopping...' }
        return
    }
    Start-CleanScan
})
$BtnClean.Add_Click({ Start-Clean })
$BtnCleanSuggested.Add_Click({ foreach ($i in $CleanItems) { $i.IsSelected = $i.Suggested }; Update-CleanStatus })
$BtnCleanNone.Add_Click({ foreach ($i in $CleanItems) { $i.IsSelected = $false }; Update-CleanStatus })
$GridClean.AddHandler([System.Windows.Controls.Primitives.ToggleButton]::CheckedEvent, [System.Windows.RoutedEventHandler]{ Update-CleanStatus })
$GridClean.AddHandler([System.Windows.Controls.Primitives.ToggleButton]::UncheckedEvent, [System.Windows.RoutedEventHandler]{ Update-CleanStatus })
$GridClean.Add_PreviewKeyDown({
    param($sender, $e)
    if ($e.Key -ne [System.Windows.Input.Key]::Space -or $null -eq $GridClean.SelectedItem) { return }
    $GridClean.SelectedItem.IsSelected = -not $GridClean.SelectedItem.IsSelected
    Update-CleanStatus
    $e.Handled = $true
})
# Double-click opens the folder in Explorer, to look before cleaning
$GridClean.Add_MouseDoubleClick({
    param($sender, $e)
    if (Get-VisualAncestor -Start $e.OriginalSource -Type ([System.Windows.Controls.Primitives.ToggleButton])) { return }
    if (-not (Get-VisualAncestor -Start $e.OriginalSource -Type ([System.Windows.Controls.DataGridRow]))) { return }
    $row = $GridClean.SelectedItem
    if ($row -and $row.Paths -and (Test-Path -LiteralPath $row.Paths[0])) { Start-Process explorer.exe -ArgumentList "/select,`"$($row.Paths[0])`"" }
})
$Window.Add_Closing({
    param($sender, $e)
    if ($CleanState.Busy -ne 'clean') { if ($CleanState.Busy -and $CleanState.Job.Progress) { $CleanState.Job.Progress.Cancel = $true }; return }
    $answer = Show-Message -Text "Cleaning is still running. Stop it and close Winsoft?" -Title "Still Cleaning" -Buttons YesNo -Icon Warning
    if ($answer -ne [System.Windows.MessageBoxResult]::Yes) { $e.Cancel = $true; return }
    $CleanState.Job.Progress.Cancel = $true
})
