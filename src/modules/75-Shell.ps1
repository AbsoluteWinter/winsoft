# ==============================================================================
# SHELL - sidebar pages and background jobs
# ==============================================================================

$Settings = Read-WinsoftSettings

function Update-Settings {
    # Save the settings; a read-only profile must not stop the app
    try { Save-WinsoftSettings -Settings $Settings }
    catch { Show-Message -Text "The settings could not be saved:`n$($_.Exception.Message)" -Title "Settings" -Icon Warning | Out-Null }
}

function Show-Page {
    param([ValidateSet('Apps', 'Clean', 'Specs', 'Policy', 'Settings', 'About')][string]$Page)
    foreach ($p in @(@('Apps', $PageApps), @('Clean', $PageClean), @('Specs', $PageSpecs), @('Policy', $PagePolicy), @('Settings', $PageSettings), @('About', $PageAbout))) {
        $p[1].Visibility = if ($p[0] -eq $Page) { 'Visible' } else { 'Collapsed' }
    }
    if ($Page -eq 'Clean') { Update-CleanStatus }
    if ($Page -eq 'Specs') { Update-SpecPage }
    if ($Page -eq 'Policy') { Update-PolicyPage }
    if ($Page -eq 'About') { Update-AboutPage }
}

$NavApps.Add_Checked({ Show-Page 'Apps' })
$NavClean.Add_Checked({ Show-Page 'Clean' })
$NavSpecs.Add_Checked({ Show-Page 'Specs' })
$NavPolicy.Add_Checked({ Show-Page 'Policy' })
$NavSettings.Add_Checked({ Show-Page 'Settings' })
$NavAbout.Add_Checked({ Show-Page 'About' })

function Start-BackgroundJob {
    <#
    .SYNOPSIS
    Run a script block in a background runspace and call back on the UI thread.

    .PARAMETER Script
    Self-contained script block with one parameter, the $Job hashtable.

    .PARAMETER OnTick
    Called about four times a second while the job runs.

    .PARAMETER OnDone
    Called once with the job's output and an error text ('' when it worked).
    #>
    param([scriptblock]$Script, [hashtable]$Job, [scriptblock]$OnTick, [scriptblock]$OnDone)

    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = 'STA'     # the shell's Recycle Bin call needs it
    $rs.ThreadOptions  = 'ReuseThread'
    $rs.Open()
    $worker = [PowerShell]::Create()
    $worker.Runspace = $rs
    [void]$worker.AddScript($Script.ToString()).AddArgument($Job)

    $jobTimer = New-Object System.Windows.Threading.DispatcherTimer
    $jobTimer.Interval = [TimeSpan]::FromMilliseconds(250)
    # Everything the handler needs travels in Tag, so several jobs can run side by side
    $jobTimer.Tag = @{ Worker = $worker; Async = $worker.BeginInvoke(); OnTick = $OnTick; OnDone = $OnDone }
    $jobTimer.Add_Tick({
        $t = $this.Tag
        if (-not $t.Async.IsCompleted) { if ($t.OnTick) { & $t.OnTick }; return }
        $this.Stop()
        $jobOutput = $null; $jobError = ''
        try { $jobOutput = $t.Worker.EndInvoke($t.Async) | Select-Object -Last 1 }
        catch { $jobError = if ($_.Exception.InnerException) { $_.Exception.InnerException.Message } else { $_.Exception.Message } }
        finally { $t.Worker.Runspace.Dispose(); $t.Worker.Dispose() }
        & $t.OnDone $jobOutput $jobError
    })
    $jobTimer.Start()
}

function Select-Folder {
    # Returns the chosen folder, or $null
    param([string]$Description, [string]$Start)
    Add-Type -AssemblyName System.Windows.Forms
    $folderDialog = New-Object System.Windows.Forms.FolderBrowserDialog
    $folderDialog.Description = $Description
    if ($Start -and (Test-Path -LiteralPath $Start)) { $folderDialog.SelectedPath = $Start }
    try { if ($folderDialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { return $folderDialog.SelectedPath } }
    finally { $folderDialog.Dispose() }
    return $null
}
