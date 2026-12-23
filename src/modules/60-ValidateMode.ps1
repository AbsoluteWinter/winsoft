# ==============================================================================
# CONSOLE MODE: -ValidateCatalog
# ==============================================================================
if ($ValidateCatalog) {
    $catalog = Get-SelectedCatalog
    $issues = New-Object System.Collections.Generic.List[string]
    foreach ($p in $catalog.Problems) { $issues.Add((T 'catalog: {0}' $p)) }

    $wingetPath = Get-WingetPath
    if (-not $wingetPath) {
        Write-Host (T 'winget is not installed, so package IDs cannot be checked.') -ForegroundColor Red
        $global:LASTEXITCODE = 1
        return
    }

    $toCheck = @($catalog.Apps | Where-Object { $_.Manager -eq 'winget' })
    $n = 0
    foreach ($app in $toCheck) {
        $n++
        Write-Host ("[{0}/{1}] {2}" -f $n, $toCheck.Count, $app.Id) -NoNewline
        $showArgs = @('show', '--id', $app.Id, '--exact', '--source', $app.Source, '--accept-source-agreements', '--disable-interactivity')
        if ($app.PinVersion) { $showArgs += @('--version', $app.PinVersion) }
        & $wingetPath @showArgs *> $null
        $code = $LASTEXITCODE
        if ($code -eq 0) { Write-Host "  ok" -ForegroundColor Green }
        else {
            Write-Host (("  " + (T 'NOT FOUND (exit 0x{0:X8})')) -f $code) -ForegroundColor Red
            $issues.Add(((T '{0} ({1}): winget show failed with 0x{2:X8}') -f $app.Id, $app.Source, $code))
        }
    }
    Write-Host (T 'pip, choco and scoop entries are not checked.') -ForegroundColor Gray

    Write-Host ""
    if ($issues.Count -eq 0) { Write-Host (T 'Catalog OK ({0}): {1} apps.' $CatalogLabel $($catalog.Apps.Count)) -ForegroundColor Green }
    else {
        Write-Host (T '{0} problem(s):' $($issues.Count)) -ForegroundColor Red
        $issues | ForEach-Object { Write-Host "  - $_" }
    }
    # No "exit" here: under irm | iex it would close the PowerShell window
    $global:LASTEXITCODE = $issues.Count
    return
}

