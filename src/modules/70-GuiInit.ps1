# ==============================================================================
# GUI MODE
# ==============================================================================

# WPF needs a single-threaded apartment. Windows PowerShell 5.1 uses STA by default.
# If not, save this script to TEMP (it may have come from irm | iex with no file on disk)
# and run that copy in an STA PowerShell window.
if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    $selfPath = Join-Path $env:TEMP ("BatchInstaller_{0}.ps1" -f [guid]::NewGuid().ToString('N'))
    Set-Content -LiteralPath $selfPath -Value $BatchInstallerMain.ToString() -Encoding UTF8
    $relaunch = @('-NoProfile', '-STA', '-ExecutionPolicy', 'Bypass', '-File', "`"$selfPath`"")
    if ($CatalogPath) { $relaunch += @('-CatalogPath', "`"$CatalogPath`"") }
    Start-Process powershell.exe -ArgumentList $relaunch
    return
}

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
