# ==============================================================================
# START
# ==============================================================================
Refresh-FilterDropdowns
Update-Status
Update-ManagerChips
# Opened again after a language change: restore the list (it may hold imported apps) and the
# ticks, and go back to Settings
$IsReopened = $null -ne $ReopenApps
if ($IsReopened) {
    $byId = @{}
    foreach ($app in $Apps) { $byId[$app.Id] = $app }
    $Apps.Clear()
    foreach ($old in $ReopenApps) {
        $app = $byId[$old.Id]
        if (-not $app) { $app = New-AppViewModel -Id $old.Id -Name $old.Name -Manager $old.Manager -Source $old.Source -Lookup $CatalogLookup }
        $app.IsSelected = $old.IsSelected
        $Apps.Add($app)
    }
    Refresh-FilterDropdowns
    Update-Status
    $NavSettings.IsChecked = $true
}
$Window.Add_ContentRendered({
    Start-InstalledAppsScan
    if ($Catalog.Problems.Count -gt 0) {
        $list = ($Catalog.Problems | Select-Object -First 15) -join "`n"
        Show-Message -Text (T 'catalog.json has {0} problem(s). The app still works; bad entries were skipped.\n\n{1}' $($Catalog.Problems.Count) $list) -Title (T 'Catalog Warnings') -Icon Warning | Out-Null
    }
    if (-not $IsReopened -and -not (Test-WingetAvailable)) {
        # Same as pressing Install on the winget chip; asks first
        Start-ManagerSetup -Which 'winget'
    }
})
$Window.ShowDialog() | Out-Null

if ($State.Reopen) {
    $ReopenApps = @($Apps | Select-Object Id, Name, Manager, Source, IsSelected)
    & $SelfBlock -CatalogPath $CatalogPath
}
