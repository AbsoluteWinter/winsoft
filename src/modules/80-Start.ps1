# ==============================================================================
# START
# ==============================================================================
Refresh-FilterDropdowns
Update-Status
Update-ManagerChips
$Window.Add_ContentRendered({
    Start-InstalledAppsScan
    if ($Catalog.Problems.Count -gt 0) {
        $list = ($Catalog.Problems | Select-Object -First 15) -join "`n"
        Show-Message -Text "catalog.json has $($Catalog.Problems.Count) problem(s). The app still works; bad entries were skipped.`n`n$list" -Title "Catalog Warnings" -Icon Warning | Out-Null
    }
    if (-not (Test-WingetAvailable)) {
        # Same as pressing Install on the winget chip; asks first
        Start-ManagerSetup -Which 'winget'
    }
})
$Window.ShowDialog() | Out-Null
