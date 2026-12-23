# ==============================================================================
# PAGE: Group Policy
# ==============================================================================

$PolicyState = @{ Process = $null; JobFile = ''; ResultFile = ''; ScriptFile = ''; Lgpo = $null; Downloading = $false }

function Get-LgpoPath {
    # Remembered once found, because reading a signature takes a moment. Checked again when the
    # page opens (Update-PolicyPage), so an install or uninstall in the meantime is noticed.
    if ($null -eq $PolicyState.Lgpo) {
        $PolicyState.Lgpo = ''
        foreach ($p in @($Settings.LgpoPath) + @(Find-WingetLgpo -PackageId $LgpoWingetId) + @($LgpoDefaultPath)) { if (Test-LgpoFile $p) { $PolicyState.Lgpo = $p; break } }
    }
    return $PolicyState.Lgpo
}

function Update-PolicyPage {
    if (-not $PolicyState.Lgpo -or -not (Test-Path -LiteralPath $PolicyState.Lgpo)) { $PolicyState.Lgpo = $null }
    $lgpoPath = Get-LgpoPath
    $busy = [bool]$PolicyState.Process
    $CardLgpo.Visibility = if ($lgpoPath) { 'Collapsed' } else { 'Visible' }
    $selectedName = if ($GridPolicy.SelectedItem) { $GridPolicy.SelectedItem.Name } else { '' }
    $list = @(Get-PolicyBackups -Folder $Settings.PolicyFolder)
    $GridPolicy.ItemsSource = $list
    if ($selectedName) { $GridPolicy.SelectedItem = $list | Where-Object { $_.Name -eq $selectedName } | Select-Object -First 1 }
    $TxtPolicyEmpty.Visibility = if ($list.Count) { 'Collapsed' } else { 'Visible' }
    $BtnPolicyBackup.IsEnabled = ([bool]$lgpoPath -and -not $busy)
    Update-PolicyButtons
}

function Update-PolicyButtons {
    $row = $GridPolicy.SelectedItem
    $BtnPolicyRestore.IsEnabled = ([bool](Get-LgpoPath) -and -not $PolicyState.Process -and $null -ne $row -and $row.IsComplete)
}

function Start-PolicyWorker {
    # Runs one backup or restore in an administrator window and shows its result here
    param([hashtable]$Work)
    $id = [guid]::NewGuid().ToString('N')
    $PolicyState.JobFile    = Join-Path $env:TEMP "winsoft_policy_$id.json"
    $PolicyState.ScriptFile = Join-Path $env:TEMP "winsoft_policy_$id.ps1"
    $PolicyState.ResultFile = Join-Path $env:TEMP "winsoft_policy_$id.result.json"
    $Work.Lgpo = Get-LgpoPath
    $Work.Folder = $Settings.PolicyFolder
    $Work.ResultPath = $PolicyState.ResultFile
    try {
        if (-not (Test-Path -LiteralPath $Settings.PolicyFolder)) { $null = New-Item -ItemType Directory -Path $Settings.PolicyFolder -Force -ErrorAction Stop }
        ConvertTo-Json -InputObject $Work | Set-Content -LiteralPath $PolicyState.JobFile -Encoding UTF8 -ErrorAction Stop
        Set-Content -LiteralPath $PolicyState.ScriptFile -Value (Get-WorkerCode $PolicyWorkerCode) -Encoding UTF8 -ErrorAction Stop
        $psArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$($PolicyState.ScriptFile)`"", '-JobPath', "`"$($PolicyState.JobFile)`"")
        $PolicyState.Process = Start-Process powershell.exe -ArgumentList $psArgs -Verb RunAs -PassThru -ErrorAction Stop
    }
    catch {
        $PolicyState.Process = $null
        Remove-Item -LiteralPath $PolicyState.JobFile, $PolicyState.ScriptFile -Force -ErrorAction SilentlyContinue
        $TxtPolicyStatus.Text = (T 'Nothing was changed: {0}' $($_.Exception.Message))
        return
    }
    $TxtPolicyStatus.Text = (T 'Working in the administrator window...')
    Update-PolicyPage

    $policyTimer = New-Object System.Windows.Threading.DispatcherTimer
    $policyTimer.Interval = [TimeSpan]::FromMilliseconds(500)
    $policyTimer.Add_Tick({
        $exited = $true
        try { $exited = $PolicyState.Process.HasExited } catch { $exited = Test-Path -LiteralPath $PolicyState.ResultFile }
        if (-not $exited) { return }
        $this.Stop()
        $PolicyState.Process = $null
        $outcome = $null
        try { $outcome = Get-Content -LiteralPath $PolicyState.ResultFile -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json } catch {}
        Remove-Item -LiteralPath $PolicyState.JobFile, $PolicyState.ScriptFile, $PolicyState.ResultFile -Force -ErrorAction SilentlyContinue
        if (-not $outcome) { $TxtPolicyStatus.Text = (T 'The administrator window closed before it finished. Check the newest backup in the list.') }
        else {
            $TxtPolicyStatus.Text = $outcome.Message
            if ($outcome.Ok) { $TxtPolicyDescription.Text = '' }
            else { Show-Message -Text $outcome.Message -Title (T 'Group Policy') -Icon Error | Out-Null }
        }
        Update-PolicyPage
    })
    $policyTimer.Start()
}

$GridPolicy.Add_SelectionChanged({ Update-PolicyButtons })

$BtnPolicyBackup.Add_Click({ Start-PolicyWorker -Work @{ Action = 'backup'; Description = $TxtPolicyDescription.Text } })

$BtnPolicyRestore.Add_Click({
    $row = $GridPolicy.SelectedItem
    if (-not $row) { return }
    $exact = [bool]$ChkPolicyExact.IsChecked
    $label = if ($row.Description) { "$($row.DateText) - $($row.Description)" } else { $row.DateText }
    $text = ((T 'Restore this backup?\n\n{0}\n\nThe current policy is backed up first, so you can go back.' $label) + "`n`n")
    $text += if ($exact) { (T 'Administrative Templates settings that are not in the backup are removed.') } else { (T 'Policies added after the backup stay.') }
    if ($row.Computer -and $row.Computer -ne $env:COMPUTERNAME) { $text += ("`n`n" + (T 'This backup was made on another computer ({0}). Its security options, such as who may sign in, will apply here.' $($row.Computer))) }
    $text += ("`n`n" + (T 'Some settings need a sign-out or restart. On a work PC, company policy still wins over local policy.'))
    if ((Show-Message -Text $text -Title (T 'Restore Group Policy') -Buttons YesNo -Icon Warning) -ne [System.Windows.MessageBoxResult]::Yes) { return }
    Start-PolicyWorker -Work @{ Action = 'restore'; Description = $label; GpoFolder = $row.GpoFolder; Exact = $exact }
})

$BtnPolicyFolder.Add_Click({
    if (Test-Path -LiteralPath $Settings.PolicyFolder) { Start-Process explorer.exe -ArgumentList "`"$($Settings.PolicyFolder)`"" }
    else { $TxtPolicyStatus.Text = (T 'The folder is created with the first backup.') }
})

$BtnLgpoBrowse.Add_Click({
    $lgpoDialog = New-Object Microsoft.Win32.OpenFileDialog
    $lgpoDialog.Title  = (T 'Choose LGPO.exe')
    $lgpoDialog.Filter = (T 'LGPO.exe|LGPO.exe|Programs (*.exe)|*.exe')
    if ($lgpoDialog.ShowDialog() -ne $true) { return }
    if (-not (Test-LgpoFile $lgpoDialog.FileName)) {
        Show-Message -Text (T 'This file has no valid Microsoft signature, so Winsoft will not run it as administrator.') -Title "LGPO.exe" -Icon Warning | Out-Null
        return
    }
    $Settings.LgpoPath = $lgpoDialog.FileName
    $PolicyState.Lgpo = $null
    Update-Settings
    Update-PolicyPage
})

$BtnLgpoDownload.Add_Click({
    $BtnLgpoDownload.IsEnabled = $false
    $BtnLgpoDownload.Content = (T 'Installing...')
    $lgpoJob = @{
        Winget = [string](Get-WingetPath); PackageId = $LgpoWingetId; Finder = ${function:Find-WingetLgpo}.ToString()
        Url = $LgpoDownloadUrl; Target = $LgpoDefaultPath
    }
    Start-BackgroundJob -Script $LgpoSetupScript -Job $lgpoJob -OnDone {
        param($lgpoSource, $setupError)
        $BtnLgpoDownload.IsEnabled = $true
        $BtnLgpoDownload.Content = (T 'Install LGPO')
        $PolicyState.Lgpo = $null
        Update-PolicyPage
        if (-not $setupError) {
            $TxtPolicyStatus.Text = if ($lgpoSource -eq 'winget') { (T 'LGPO.exe is ready, installed with winget.') } else { (T 'LGPO.exe is ready, downloaded from Microsoft.') }
            if ($lgpoSource -eq 'winget') { Start-InstalledAppsScan }    # shows it as installed in the app list
            return
        }
        $answer = Show-Message -Text (T 'LGPO could not be installed:\n{0}\n\nOpen Microsoft''s download page? Tick LGPO.zip there, unpack it, then use "I have it...".' $setupError) -Title "LGPO.exe" -Buttons YesNo -Icon Warning
        if ($answer -eq [System.Windows.MessageBoxResult]::Yes) { Start-Process $LgpoDownloadPage }
    }
})
