# ==============================================================================
# PAGE: Utilities
# ==============================================================================

. $TweakLibrary
$TweakUi = @{ Boxes = @{}; States = @{}; Process = $null; Files = @(); Explorer = $false; Problems = @() }

foreach ($section in @($Tweaks | ForEach-Object { $_.Section } | Select-Object -Unique)) {
    $card = New-Object System.Windows.Controls.Border
    $card.Style = $Window.FindResource('Card')
    $stack = New-Object System.Windows.Controls.StackPanel
    $title = New-Object System.Windows.Controls.TextBlock
    $title.Text = T $section
    $title.Style = $Window.FindResource('CardTitle')
    [void]$stack.Children.Add($title)
    foreach ($tweak in @($Tweaks | Where-Object { $_.Section -eq $section })) {
        $label = New-Object System.Windows.Controls.TextBlock
        $label.Text = (T $tweak.Name) + $(if ($tweak.Admin) { ("  " + (T '(needs admin rights)')) } else { '' })
        $label.Foreground = '#111827'
        $label.TextWrapping = 'Wrap'
        $hint = New-Object System.Windows.Controls.TextBlock
        $hint.Text = T $tweak.Note
        $hint.Style = $Window.FindResource('PageHint')
        $texts = New-Object System.Windows.Controls.StackPanel
        [void]$texts.Children.Add($label)
        [void]$texts.Children.Add($hint)
        $box = New-Object System.Windows.Controls.CheckBox
        $box.Content = $texts
        $box.Margin = '0,12,0,0'
        $box.Tag = $hint
        $box.Add_Click({ Update-TweakButtons })
        $TweakUi.Boxes[$tweak.Id] = $box
        [void]$stack.Children.Add($box)
    }
    $card.Child = $stack
    [void]$PanelTweaks.Children.Add($card)
}

function Get-TweakChanges {
    # Ticks that differ from what Windows has now
    foreach ($tweak in $Tweaks) {
        $box = $TweakUi.Boxes[$tweak.Id]
        $now = $TweakUi.States[$tweak.Id]
        if ($box.IsEnabled -and @('on', 'off') -contains $now -and ([bool]$box.IsChecked) -ne ($now -eq 'on')) {
            [PSCustomObject]@{ Id = $tweak.Id; On = [bool]$box.IsChecked; Admin = $tweak.Admin; Explorer = $tweak.Explorer }
        }
    }
}

function Update-TweakButtons {
    $count = @(Get-TweakChanges).Count
    $BtnTweakApply.IsEnabled = ($count -gt 0 -and -not $TweakUi.Process)
    $BtnTweakApply.Content = if ($count -gt 0) { (T 'Apply {0} change(s)' $count) } else { (T 'Apply') }
}

function Update-TweaksPage {
    # Reads the real state from Windows, and drops ticks that were not applied
    if ($TweakUi.Process) { return }
    foreach ($tweak in $Tweaks) {
        $box = $TweakUi.Boxes[$tweak.Id]
        $now = Get-TweakState $tweak
        $TweakUi.States[$tweak.Id] = $now
        $canChange = @('on', 'off') -contains $now
        $box.IsChecked = ($now -eq 'on')
        $box.IsEnabled = $canChange
        $box.Opacity = if ($canChange) { 1 } else { 0.55 }
        $box.Tag.Text = if ($canChange) { T $tweak.Note } else { $now }
    }
    Update-TweakButtons
}

function Complete-TweakChanges {
    param([string[]]$Problems)
    Update-TweaksPage
    if ($Problems.Count) {
        $TxtTweakStatus.Text = (T 'Not everything could be changed.')
        Show-Message -Text (((T 'Not everything could be changed:') + "`n`n") + (($Problems | ForEach-Object { "- $_" }) -join "`n")) -Title (T 'Utilities') -Icon Warning | Out-Null
    }
    else { $TxtTweakStatus.Text = 'Done.' }
    if ($TweakUi.Explorer) { $TxtTweakStatus.Text += (" " + (T 'Restart Explorer to see the changes.')) }
}

function Start-TweakChanges {
    $changes = @(Get-TweakChanges)
    if ($changes.Count -eq 0) { return }
    if (@($changes | Where-Object { $_.Id -eq 'run-ps1' -and $_.On }).Count) {
        $answer = Show-Message -Text (T 'Run .ps1 files with a double-click?\n\nWindows opens scripts in an editor on purpose. After this change, one double-click runs a script with your rights. Unsigned scripts from the internet stay blocked.') -Title (T 'Run Scripts with a Double-Click') -Buttons YesNo -Icon Warning
        if ($answer -ne [System.Windows.MessageBoxResult]::Yes) {
            $TweakUi.Boxes['run-ps1'].IsChecked = $false
            Update-TweakButtons
            return
        }
    }
    $TweakUi.Explorer = @($changes | Where-Object { $_.Explorer }).Count -gt 0
    $user  = @($changes | Where-Object { -not $_.Admin })
    $admin = @($changes | Where-Object { $_.Admin })
    if ($IsElevated) { $user = $changes; $admin = @() }
    $TweakUi.Problems = [string[]]@(if ($user.Count) { Invoke-TweakChanges -Changes $user })
    if ($admin.Count -eq 0) { Complete-TweakChanges -Problems $TweakUi.Problems; return }

    $id = [guid]::NewGuid().ToString('N')
    $jobFile    = Join-Path $env:TEMP "winsoft_tweaks_$id.json"
    $scriptFile = Join-Path $env:TEMP "winsoft_tweaks_$id.ps1"
    $resultFile = Join-Path $env:TEMP "winsoft_tweaks_$id.result.json"
    $TweakUi.Files = @($jobFile, $scriptFile, $resultFile)
    try {
        ConvertTo-Json -Depth 4 -InputObject @{ Changes = @($admin | Select-Object Id, On); ResultPath = $resultFile } | Set-Content -LiteralPath $jobFile -Encoding UTF8 -ErrorAction Stop
        Set-Content -LiteralPath $scriptFile -Value (Get-WorkerCode $TweakWorkerCode) -Encoding UTF8 -ErrorAction Stop
        $TweakUi.Process = Start-Process powershell.exe -Verb RunAs -WindowStyle Hidden -PassThru -ErrorAction Stop -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$scriptFile`"", '-JobPath', "`"$jobFile`"")
    }
    catch {
        $TweakUi.Process = $null
        Remove-Item -LiteralPath $TweakUi.Files -Force -ErrorAction SilentlyContinue
        Complete-TweakChanges -Problems ($TweakUi.Problems + @((T 'Changes that need admin rights: {0}' $($_.Exception.Message))))
        return
    }
    $TxtTweakStatus.Text = (T 'Applying the changes that need admin rights...')
    Update-TweakButtons
    $tweakTimer = New-Object System.Windows.Threading.DispatcherTimer
    $tweakTimer.Interval = [TimeSpan]::FromMilliseconds(300)
    $tweakTimer.Add_Tick({
        $exited = $true
        try { $exited = $TweakUi.Process.HasExited } catch { $exited = Test-Path -LiteralPath $TweakUi.Files[2] }
        if (-not $exited) { return }
        $this.Stop()
        $TweakUi.Process = $null
        try { $adminProblems = @((Get-Content -LiteralPath $TweakUi.Files[2] -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json).Problems | Where-Object { $_ }) }
        catch { $adminProblems = @((T 'Changes that need admin rights: the admin step did not finish')) }
        Remove-Item -LiteralPath $TweakUi.Files -Force -ErrorAction SilentlyContinue
        Complete-TweakChanges -Problems ($TweakUi.Problems + $adminProblems)
    })
    $tweakTimer.Start()
}

$BtnTweakApply.Add_Click({ Start-TweakChanges })
$BtnRestartExplorer.Add_Click({
    $answer = Show-Message -Text (T 'Restart Explorer now?\n\nOpen folder windows close, and the taskbar disappears for a moment. Wait until file copies are finished.') -Title (T 'Restart Explorer') -Buttons YesNo -Icon Question
    if ($answer -ne [System.Windows.MessageBoxResult]::Yes) { return }
    # Only this user's session: other people may be signed in too
    $session = [System.Diagnostics.Process]::GetCurrentProcess().SessionId
    Get-Process -Name explorer -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -eq $session } | Stop-Process -Force -ErrorAction SilentlyContinue
    $TweakUi.Explorer = $false
    $TxtTweakStatus.Text = (T 'Explorer was restarted.')
    # Windows starts it again by itself. If not, do it here, but never as administrator.
    $explorerTimer = New-Object System.Windows.Threading.DispatcherTimer
    $explorerTimer.Interval = [TimeSpan]::FromSeconds(4)
    $explorerTimer.Add_Tick({
        $this.Stop()
        $here = [System.Diagnostics.Process]::GetCurrentProcess().SessionId
        if (@(Get-Process -Name explorer -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -eq $here }).Count) { return }
        if ($IsElevated) { $TxtTweakStatus.Text = (T 'Explorer did not come back. Press Ctrl+Shift+Esc, then Run new task, and type explorer.') }
        else { Start-Process explorer.exe }
    })
    $explorerTimer.Start()
})
