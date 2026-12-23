# ==============================================================================
# Tweaks.ps1 - the Windows settings on the Utilities page
#
# Every tweak can be turned on and off again, and "off" means the Windows default.
# Per-user keys are used where Windows allows it, so only the tweaks marked Admin need an
# admin prompt. The library is one script block, because the elevated worker loads the same code.
#
# Fields: Id, Section, Name, Note, Admin, Explorer (shows after Explorer restarts) and
#   Get  returns 'on', 'off', or a sentence that says why it cannot be changed here
#   On / Off  make the change
# ==============================================================================

$TweakLibrary = {
# Tests set this to a key below HKCU, and then nothing outside it is touched
if (-not (Test-Path Variable:TweakTestRoot)) { $TweakTestRoot = '' }

function Open-TweakKey {
    # Hive: CU or LM. Returns $null when the key does not exist and -Create is not given.
    param([string]$Hive, [string]$Path, [switch]$Create, [switch]$Write)
    $view = if ([Environment]::Is64BitOperatingSystem) { [Microsoft.Win32.RegistryView]::Registry64 } else { [Microsoft.Win32.RegistryView]::Registry32 }
    if ($TweakTestRoot) { $Path = "$TweakTestRoot\$Hive\$Path"; $Hive = 'CU' }
    $hiveId = if ($Hive -eq 'LM') { [Microsoft.Win32.RegistryHive]::LocalMachine } else { [Microsoft.Win32.RegistryHive]::CurrentUser }
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey($hiveId, $view)
    try {
        if ($Create) { return $base.CreateSubKey($Path) }
        return $base.OpenSubKey($Path, [bool]$Write)
    }
    finally { $base.Dispose() }
}
function Get-TweakValue {
    # The value named '' is the default value of the key
    param([string]$Hive, [string]$Path, [string]$Name)
    $key = Open-TweakKey $Hive $Path
    if ($null -eq $key) { return $null }
    try { return $key.GetValue($Name, $null, 'DoNotExpandEnvironmentNames') } finally { $key.Dispose() }
}
function Set-TweakValue {
    param([string]$Hive, [string]$Path, [string]$Name, $Value)
    $kind = if ($Value -is [int]) { [Microsoft.Win32.RegistryValueKind]::DWord } else { [Microsoft.Win32.RegistryValueKind]::String }
    $key = Open-TweakKey $Hive $Path -Create
    try { $key.SetValue($Name, $Value, $kind) } finally { $key.Dispose() }
}
function Remove-TweakValue {
    param([string]$Hive, [string]$Path, [string]$Name)
    $key = Open-TweakKey $Hive $Path -Write
    if ($null -eq $key) { return }
    try { $key.DeleteValue($Name, $false) } finally { $key.Dispose() }
}
function Remove-TweakKey {
    # Removes one key with everything below it. The parent key must exist.
    param([string]$Hive, [string]$Path)
    $cut = $Path.LastIndexOf('\')
    $parent = Open-TweakKey $Hive $Path.Substring(0, $cut) -Write
    if ($null -eq $parent) { return }
    try { $parent.DeleteSubKeyTree($Path.Substring($cut + 1), $false) } finally { $parent.Dispose() }
}
function Get-OnOff { param([bool]$On) if ($On) { 'on' } else { 'off' } }

$ClassicMenuKey = 'Software\Classes\CLSID\{86ca1aa0-34aa-4e8b-a509-50c905bae2a2}'
$AdvancedKey    = 'Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
$BackgroundKey  = 'Software\Classes\Directory\Background\shell'
$Ps1ShellKey    = 'Software\Classes\Microsoft.PowerShellScript.1\Shell'
$DesktopIconKey = 'Software\Microsoft\Windows\CurrentVersion\Explorer\HideDesktopIcons\NewStartPanel'
$SpotlightIcon  = '{2cc5ca98-6485-489a-920e-b3e88a6ccce3}'
$SpotlightKey   = 'Software\Microsoft\Windows\CurrentVersion\DesktopSpotlight\Settings'
$IsWindows11    = [Environment]::OSVersion.Version.Build -ge 22000
$PowerShellExe  = '%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe'.Replace('%SystemRoot%', $env:SystemRoot)

# The folder is read back from the command line as plain text. Pasting it into the command, as
# most guides do, breaks on names with an apostrophe and could even run part of the name. The
# text after # is a comment for PowerShell. "%V\." keeps "D:\" from escaping the last quote.
$OpenPowerShellCommand = "`"$PowerShellExe`" -NoExit -Command `"Set-Location -LiteralPath ([Environment]::GetCommandLineArgs()[-1]) #`" `"%V\.`""
$OpenCmdCommand = "`"$env:SystemRoot\System32\cmd.exe`" /s /k pushd `"%V`""
# RemoteSigned: own scripts run, unsigned scripts from the internet stay blocked
$RunPs1Command = "`"$PowerShellExe`" -NoExit -ExecutionPolicy RemoteSigned -File `"%1`""

$Tweaks = @(
    @{ Id = 'classic-menu'; Section = 'Explorer'; Name = 'Classic right-click menu'; Admin = $false; Explorer = $true
       Note = 'Shows the full menu at once, without "Show more options".'
       Get = { if (-not $IsWindows11) { (T 'Windows 10 already has the classic menu.') } else { Get-OnOff ((Get-TweakValue CU "$ClassicMenuKey\InprocServer32" '') -eq '' -and $null -ne (Get-TweakValue CU "$ClassicMenuKey\InprocServer32" '')) } }
       On = { Set-TweakValue CU "$ClassicMenuKey\InprocServer32" '' '' }
       Off = { Remove-TweakKey CU $ClassicMenuKey } }
    @{ Id = 'file-extensions'; Section = 'Explorer'; Name = 'Show file extensions'; Admin = $false; Explorer = $true
       Note = 'Shows "invoice.pdf.exe" instead of "invoice.pdf", so a disguised program is easier to spot.'
       Get = { Get-OnOff ((Get-TweakValue CU $AdvancedKey 'HideFileExt') -eq 0 -and $null -ne (Get-TweakValue CU $AdvancedKey 'HideFileExt')) }
       On = { Set-TweakValue CU $AdvancedKey 'HideFileExt' 0 }
       Off = { Set-TweakValue CU $AdvancedKey 'HideFileExt' 1 } }
    @{ Id = 'hidden-files'; Section = 'Explorer'; Name = 'Show hidden files'; Admin = $false; Explorer = $true
       Note = 'Protected Windows system files stay hidden.'
       Get = { Get-OnOff ((Get-TweakValue CU $AdvancedKey 'Hidden') -eq 1) }
       On = { Set-TweakValue CU $AdvancedKey 'Hidden' 1 }
       Off = { Set-TweakValue CU $AdvancedKey 'Hidden' 2 } }
    @{ Id = 'open-this-pc'; Section = 'Explorer'; Name = 'Open Explorer to This PC'; Admin = $false; Explorer = $false
       Note = 'New Explorer windows start at This PC with your drives, instead of Home or Quick access.'
       Get = { Get-OnOff ((Get-TweakValue CU $AdvancedKey 'LaunchTo') -eq 1) }
       On = { Set-TweakValue CU $AdvancedKey 'LaunchTo' 1 }
       Off = { Remove-TweakValue CU $AdvancedKey 'LaunchTo' } }

    @{ Id = 'powershell-here'; Section = 'Right-click menu'; Name = 'Open PowerShell Here'; Admin = $false; Explorer = $false
       Note = 'When you right-click an empty spot in a folder or on the desktop. In the new Windows 11 menu it is under "Show more options".'
       Get = { Get-OnOff ((Get-TweakValue CU "$BackgroundKey\Winsoft.PowerShell\command" '') -eq $OpenPowerShellCommand) }
       On = {
           Set-TweakValue CU "$BackgroundKey\Winsoft.PowerShell" '' (T 'Open PowerShell Here')
           Set-TweakValue CU "$BackgroundKey\Winsoft.PowerShell" 'Icon' "$PowerShellExe,0"
           Set-TweakValue CU "$BackgroundKey\Winsoft.PowerShell\command" '' $OpenPowerShellCommand
       }
       Off = { Remove-TweakKey CU "$BackgroundKey\Winsoft.PowerShell" } }
    @{ Id = 'cmd-here'; Section = 'Right-click menu'; Name = 'Open CMD Here'; Admin = $false; Explorer = $false
       Note = 'When you right-click an empty spot in a folder or on the desktop. In the new Windows 11 menu it is under "Show more options".'
       Get = { Get-OnOff ((Get-TweakValue CU "$BackgroundKey\Winsoft.Cmd\command" '') -eq $OpenCmdCommand) }
       On = {
           Set-TweakValue CU "$BackgroundKey\Winsoft.Cmd" '' (T 'Open CMD Here')
           Set-TweakValue CU "$BackgroundKey\Winsoft.Cmd" 'Icon' "$env:SystemRoot\System32\cmd.exe,0"
           Set-TweakValue CU "$BackgroundKey\Winsoft.Cmd\command" '' $OpenCmdCommand
       }
       Off = { Remove-TweakKey CU "$BackgroundKey\Winsoft.Cmd" } }
    @{ Id = 'new-txt'; Section = 'Right-click menu'; Name = 'New > Text Document'; Admin = $false; Explorer = $true
       Note = 'Brings the entry back when it is missing.'
       Get = {
           if ($null -ne (Get-TweakValue LM 'Software\Classes\.txt\ShellNew' 'NullFile') -or $null -ne (Get-TweakValue LM 'Software\Classes\.txt\ShellNew' 'ItemName')) { (T 'Windows already has this entry.') }
           else { Get-OnOff ($null -ne (Get-TweakValue CU 'Software\Classes\.txt\ShellNew' 'NullFile')) }
       }
       On = { Set-TweakValue CU 'Software\Classes\.txt\ShellNew' 'NullFile' '' }
       Off = { Remove-TweakKey CU 'Software\Classes\.txt\ShellNew' } }
    @{ Id = 'new-ps1'; Section = 'Right-click menu'; Name = 'New > PowerShell Script'; Admin = $false; Explorer = $true
       Note = 'Makes an empty .ps1 file. Windows shows it under its own name for the file type.'
       Get = { Get-OnOff ($null -ne (Get-TweakValue CU 'Software\Classes\.ps1\ShellNew' 'NullFile')) }
       On = { Set-TweakValue CU 'Software\Classes\.ps1\ShellNew' 'NullFile' '' }
       Off = { Remove-TweakKey CU 'Software\Classes\.ps1\ShellNew' } }
    @{ Id = 'run-ps1'; Section = 'Right-click menu'; Name = 'Double-click runs .ps1 files'; Admin = $false; Explorer = $true
       Note = 'Careful: Windows opens scripts in an editor on purpose, so a script cannot run by accident. Unsigned scripts from the internet stay blocked.'
       Get = {
           $choice = Get-TweakValue CU 'Software\Microsoft\Windows\CurrentVersion\Explorer\FileExts\.ps1\UserChoice' 'ProgId'
           $isOn = (Get-TweakValue CU $Ps1ShellKey '') -eq 'Winsoft.Run'
           if ($choice -and $choice -ne 'Microsoft.PowerShellScript.1' -and -not $isOn) { (T 'You chose a default app for .ps1 files, and Windows lets only you change that (Settings > Apps > Default apps).') }
           else { Get-OnOff $isOn }
       }
       On = {
           $before = Get-TweakValue CU $Ps1ShellKey ''
           if ($before -and $before -ne 'Winsoft.Run') { Set-TweakValue CU $Ps1ShellKey 'Winsoft.Previous' $before }
           Set-TweakValue CU "$Ps1ShellKey\Winsoft.Run" '' (T 'Run and keep the window open')
           Set-TweakValue CU "$Ps1ShellKey\Winsoft.Run" 'Icon' "$PowerShellExe,0"
           Set-TweakValue CU "$Ps1ShellKey\Winsoft.Run\command" '' $RunPs1Command
           Set-TweakValue CU $Ps1ShellKey '' 'Winsoft.Run'
       }
       Off = {
           $before = Get-TweakValue CU $Ps1ShellKey 'Winsoft.Previous'
           if ($before) { Set-TweakValue CU $Ps1ShellKey '' $before } else { Remove-TweakValue CU $Ps1ShellKey '' }
           Remove-TweakValue CU $Ps1ShellKey 'Winsoft.Previous'
           Remove-TweakKey CU "$Ps1ShellKey\Winsoft.Run"
       } }

    @{ Id = 'long-paths'; Section = 'System'; Name = 'Long paths'; Admin = $true; Explorer = $false
       Note = 'Lets programs that support it use paths over 260 characters, for example Git, Python and Node.js. Restart those programs afterwards.'
       Get = { Get-OnOff ((Get-TweakValue LM 'SYSTEM\CurrentControlSet\Control\FileSystem' 'LongPathsEnabled') -eq 1) }
       On = { Set-TweakValue LM 'SYSTEM\CurrentControlSet\Control\FileSystem' 'LongPathsEnabled' 1 }
       Off = { Set-TweakValue LM 'SYSTEM\CurrentControlSet\Control\FileSystem' 'LongPathsEnabled' 0 } }

    @{ Id = 'no-spotlight'; Section = 'Desktop and taskbar'; Name = 'Turn off Spotlight on the desktop'; Admin = $false; Explorer = $true
       Note = 'Removes the "Learn about this picture" icon. If Spotlight is your wallpaper now, the Windows picture takes its place. To use Spotlight again, also choose it in Settings > Personalization > Background.'
       Get = {
           if (-not $IsWindows11) { (T 'Only Windows 11 has Spotlight on the desktop.') }
           else { Get-OnOff ((Get-TweakValue CU $DesktopIconKey $SpotlightIcon) -eq 1 -and (Get-TweakValue CU $SpotlightKey 'EnabledState') -ne 1) }
       }
       On = {
           # BackgroundType 3 = Spotlight is the wallpaper right now. Any other wallpaper is left alone.
           $isWallpaper = (Get-TweakValue CU 'Software\Microsoft\Windows\CurrentVersion\Explorer\Wallpapers' 'BackgroundType') -eq 3 -or (Get-TweakValue CU $SpotlightKey 'EnabledState') -eq 1
           Set-TweakValue CU $SpotlightKey 'EnabledState' 0
           Set-TweakValue CU $DesktopIconKey $SpotlightIcon 1
           if ($isWallpaper -and -not $TweakTestRoot) { Set-DefaultWallpaper }
       }
       Off = { Remove-TweakValue CU $DesktopIconKey $SpotlightIcon } }
    @{ Id = 'no-widgets'; Section = 'Desktop and taskbar'; Name = 'Turn off Widgets and News and interests'; Admin = $true; Explorer = $true
       Note = 'For every user of this PC. Uses the Windows policy, which Microsoft does not list for Home editions, so it may do nothing there.'
       Get = { Get-OnOff ($(if ($IsWindows11) { Get-TweakValue LM 'SOFTWARE\Policies\Microsoft\Dsh' 'AllowNewsAndInterests' } else { Get-TweakValue LM 'SOFTWARE\Policies\Microsoft\Windows\Windows Feeds' 'EnableFeeds' }) -eq 0) }
       On = {
           if ($IsWindows11) { Set-TweakValue LM 'SOFTWARE\Policies\Microsoft\Dsh' 'AllowNewsAndInterests' 0 }
           else { Set-TweakValue LM 'SOFTWARE\Policies\Microsoft\Windows\Windows Feeds' 'EnableFeeds' 0 }
       }
       Off = {
           Remove-TweakValue LM 'SOFTWARE\Policies\Microsoft\Dsh' 'AllowNewsAndInterests'
           Remove-TweakValue LM 'SOFTWARE\Policies\Microsoft\Windows\Windows Feeds' 'EnableFeeds'
       } }
)

function Set-DefaultWallpaper {
    $picture = Join-Path $env:SystemRoot 'Web\Wallpaper\Windows\img0.jpg'
    if (-not (Test-Path -LiteralPath $picture)) { return }
    if (-not ('WinsoftWallpaper.Native' -as [type])) {
        Add-Type -Namespace WinsoftWallpaper -Name Native -MemberDefinition '[System.Runtime.InteropServices.DllImport("user32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)] public static extern int SystemParametersInfoW(int action, int param, string value, int flags);'
    }
    # 20 = SPI_SETDESKWALLPAPER, 3 = save it and tell running programs
    [void][WinsoftWallpaper.Native]::SystemParametersInfoW(20, 0, $picture, 3)
}

function Get-TweakState {
    # 'on', 'off' or a reason. A value that cannot be read must not stop the page.
    param([hashtable]$Tweak)
    try { return [string](& $Tweak.Get) } catch { return (T 'Could not be read: {0}' $($_.Exception.Message)) }
}

function Invoke-TweakChanges {
    <#
    .SYNOPSIS
    Turn tweaks on or off and check that each change arrived.

    .PARAMETER Changes
    Objects with Id and On. Unknown Ids are ignored.

    .OUTPUTS
    One text per change that failed; nothing when all is well.
    #>
    param([object[]]$Changes)
    foreach ($change in $Changes) {
        $tweak = $Tweaks | Where-Object { $_.Id -eq $change.Id } | Select-Object -First 1
        if (-not $tweak) { continue }
        try {
            if ($change.On) { & $tweak.On } else { & $tweak.Off }
            $want = Get-OnOff ([bool]$change.On)
            if ((Get-TweakState $tweak) -ne $want) { (T '{0}: Windows did not keep the change' $(T $tweak.Name)) }
        }
        catch { "$(T $tweak.Name): $($_.Exception.Message)" }
    }
}
}

# Runs elevated for the tweaks marked Admin. The changes come from a JSON file with Ids only.
$TweakWorkerCode = @'
$ErrorActionPreference = 'Stop'
$job = Get-Content -LiteralPath $JobPath -Raw -Encoding UTF8 | ConvertFrom-Json
$adminIds = @($Tweaks | Where-Object { $_.Admin } | ForEach-Object { $_.Id })
$problems = @(Invoke-TweakChanges -Changes @($job.Changes | Where-Object { $adminIds -contains $_.Id }))
[IO.File]::WriteAllText($job.ResultPath, (ConvertTo-Json -InputObject @{ Problems = $problems }), (New-Object System.Text.UTF8Encoding $false))
'@
$TweakWorkerCode = "param([string]`$JobPath)`r`n" + $TweakLibrary.ToString() + "`r`n" + $TweakWorkerCode
