<#
.SYNOPSIS
Windows Software Batch Installer v2.3.0 - single-file edition for irm | iex.

.DESCRIPTION
Pick apps in a GUI and install them with winget, pip, Chocolatey or Scoop. Everything is in
this one file, including the app catalog, so it can run straight from a URL.
It can also free space taken by dev tools (package caches, project folders, Docker, WSL) and
back up or restore Local Group Policy.
The GUI can install winget, Chocolatey and Scoop themselves, and the install script sets up
Chocolatey or Scoop by itself when a ticked app needs it.

Run it (Windows PowerShell 5.1, normal window, not elevated):

    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 3072; irm <URL> | iex

With options (irm | iex cannot pass arguments, so use one of these):

    & ([scriptblock]::Create((irm <URL>))) -ValidateCatalog
    & ([scriptblock]::Create((irm <URL>))) -CatalogPath \\server\share\installer\catalog.json

    $env:BATCHINSTALLER_CATALOG = 'https://server/installer/catalog.json'; irm <URL> | iex
    $env:BATCHINSTALLER_VALIDATE = '1'; irm <URL> | iex

The file is plain ASCII with no byte order mark on purpose: Windows PowerShell 5.1's
irm may decode a download as Latin-1, which would break any other character.

.PARAMETER CatalogPath
Use this catalog.json instead of the built-in list. Local path, UNC path or http(s) URL.

.PARAMETER ValidateCatalog
Do not open the GUI. Check the catalog and ask winget whether every winget / msstore ID
still exists. $LASTEXITCODE = number of problems.
#>
param(
    [string]$CatalogPath,
    [switch]$ValidateCatalog
)

# Everything runs inside one script block, so nothing is left behind in the caller's
# session, "return" is safe under iex, and the block can save itself to a file when needed.
$BatchInstallerMain = {
param(
    [string]$CatalogPath,
    [switch]$ValidateCatalog
)

# Options for irm | iex, which cannot pass arguments
if ([string]::IsNullOrWhiteSpace($CatalogPath) -and $env:BATCHINSTALLER_CATALOG) { $CatalogPath = $env:BATCHINSTALLER_CATALOG }
if (-not $ValidateCatalog -and $env:BATCHINSTALLER_VALIDATE -eq '1') { $ValidateCatalog = [switch]$true }

if ($env:OS -ne 'Windows_NT') { Write-Host "This installer only runs on Windows." -ForegroundColor Red; return }
if ($PSVersionTable.PSVersion.Major -lt 5) { Write-Host "This installer needs Windows PowerShell 5.1 or later." -ForegroundColor Red; return }
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch {}

# ==============================================================================
# Common.ps1 - metadata, safety helpers and catalog loading
# No WPF code here, so tests can dot-source this file on any machine.
# ==============================================================================

$ScriptName        = "Windows Software Batch Installer"
$ScriptVersion     = "2.3.0"
$ScriptReleaseDate = "2026-12-24"
$ScriptAuthor      = "Nam Hoang"
$ScriptRepoUrl     = "https://github.com/AbsoluteWinter/winsoft"


function Test-PackageIdSafe {
    <#
    .SYNOPSIS
    Return $true when a package ID only uses characters that are safe in a generated script.

    .PARAMETER Id
    Package ID (winget, msstore, pip, choco or scoop). Also used for pinned version strings.
    #>
    [OutputType([bool])]
    param([AllowNull()][AllowEmptyString()][string]$Id)

    # Allows "Notepad++.Notepad++", "Microsoft.VCRedist.2015+.x64", "9NQ7512CXL7T", "1.2.3-beta+4"
    # and one "/" for Scoop's "bucket/app" form, for example "extras/vscode"
    return (-not [string]::IsNullOrWhiteSpace($Id)) -and ($Id -match '^[A-Za-z0-9][A-Za-z0-9._+\-]*(/[A-Za-z0-9][A-Za-z0-9._+\-]*)?$')
}

function ConvertTo-PsSingleQuoted {
    <#
    .SYNOPSIS
    Turn any text into a PowerShell single-quoted string literal.

    .EXAMPLE
    ConvertTo-PsSingleQuoted "Thio's"    # -> 'Thio''s'
    #>
    [OutputType([string])]
    param([AllowNull()][AllowEmptyString()][string]$Text)

    return "'" + ([string]$Text -replace "'", "''") + "'"
}

function Get-JsonValue {
    # Read an optional property from a ConvertFrom-Json object, with a default
    param($Object, [string]$Name, $Default = $null)
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -eq $prop -or $null -eq $prop.Value -or ([string]$prop.Value) -eq '') { return $Default }
    return $prop.Value
}

function Read-AppCatalog {
    <#
    .SYNOPSIS
    Load and validate catalog.json.

    .DESCRIPTION
    Returns an object with:
      Apps     - list of app records (Id, Name, Manager, Source, Group, Tags, IsPaid, Note, PinVersion)
      Presets  - ordered dictionary: key -> @{ Key; Label; Ids }
      Problems - list of human readable problems; bad entries are skipped, not fatal.
    Throws only when the file is missing or is not valid JSON.

    .PARAMETER Path
    Local path, UNC path (\\server\share\installer\catalog.json) or http(s) URL.

    .PARAMETER Json
    Catalog text. Used instead of -Path when given.
    #>
    param([string]$Path, [string]$Json)

    if ([string]::IsNullOrWhiteSpace($Json)) {
        if ([string]::IsNullOrWhiteSpace($Path)) { throw "Read-AppCatalog needs -Path or -Json." }
        if ($Path -match '^https?://') {
            $resp = Invoke-WebRequest -Uri $Path -UseBasicParsing -ErrorAction Stop
            $Json = if ($resp.Content -is [byte[]]) { [System.Text.Encoding]::UTF8.GetString($resp.Content) } else { [string]$resp.Content }
        }
        else {
            if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "Catalog file not found: $Path" }
            $Json = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
        }
    }
    # Drop a UTF-8 byte order mark, whether decoded correctly or read as Latin-1
    $Json = $Json.TrimStart([char]0xFEFF)
    $latin1Bom = [string][char]0xEF + [char]0xBB + [char]0xBF
    if ($Json.StartsWith($latin1Bom)) { $Json = $Json.Substring(3) }
    $doc = $Json | ConvertFrom-Json

    $apps     = New-Object System.Collections.Generic.List[object]
    $problems = New-Object System.Collections.Generic.List[string]
    $seen     = @{}

    $schema = [int](Get-JsonValue $doc 'schema_version' 0)
    if ($schema -ne 1) { $problems.Add("schema_version is $schema, expected 1. Loading anyway.") }

    $index = 0
    foreach ($a in @($doc.apps)) {
        $index++
        $id = [string](Get-JsonValue $a 'id' '')
        if (-not (Test-PackageIdSafe $id)) {
            $problems.Add("apps[$index]: id '$id' is missing or has characters that are not allowed. Skipped.")
            continue
        }
        $key = $id.ToLowerInvariant()
        if ($seen.ContainsKey($key)) {
            $problems.Add("apps[$index]: duplicate id '$id'. Skipped.")
            continue
        }
        $manager = ([string](Get-JsonValue $a 'manager' 'winget')).ToLowerInvariant()
        if (@('winget', 'pip', 'choco', 'chocolatey', 'scoop') -notcontains $manager) {
            $problems.Add("apps[$index]: '$id' has unknown manager '$manager'. Skipped.")
            continue
        }
        $pin = [string](Get-JsonValue $a 'version' '')
        if ($pin -and -not (Test-PackageIdSafe $pin)) {
            $problems.Add("apps[$index]: '$id' has an invalid pinned version '$pin'. Using latest instead.")
            $pin = ''
        }

        $seen[$key] = $true
        $apps.Add([PSCustomObject]@{
            Id         = $id
            Name       = [string](Get-JsonValue $a 'name' $id)
            Manager    = $manager
            Source     = ([string](Get-JsonValue $a 'source' $manager)).ToLowerInvariant()
            Group      = [string](Get-JsonValue $a 'group' '')
            Tags       = [string[]]@(Get-JsonValue $a 'tags' @())
            IsPaid     = [bool](Get-JsonValue $a 'paid' $false)
            Note       = [string](Get-JsonValue $a 'note' '')
            PinVersion = $pin
        })
    }

    $presets = [ordered]@{}
    foreach ($p in @($doc.presets)) {
        $pkey = [string](Get-JsonValue $p 'key' '')
        if ([string]::IsNullOrWhiteSpace($pkey)) { $problems.Add("A preset has no key. Skipped."); continue }
        $ids = New-Object System.Collections.Generic.List[string]
        foreach ($pid2 in @(Get-JsonValue $p 'ids' @())) {
            if ($seen.ContainsKey(([string]$pid2).ToLowerInvariant())) { $ids.Add([string]$pid2) }
            else { $problems.Add("Preset '$pkey' lists '$pid2', which is not in apps. Ignored.") }
        }
        $presets[$pkey] = [PSCustomObject]@{
            Key   = $pkey
            Label = [string](Get-JsonValue $p 'label' $pkey)
            Ids   = $ids.ToArray()
        }
    }

    return [PSCustomObject]@{
        Apps     = $apps.ToArray()
        Presets  = $presets
        Problems = $problems.ToArray()
    }
}

# ==============================================================================
# Settings.ps1 - user settings, kept in %APPDATA%\Winsoft\settings.json
# The file is only written when the user changes something.
# ==============================================================================

$SettingsPath = Join-Path $env:APPDATA 'Winsoft\settings.json'

function Read-WinsoftSettings {
    <#
    .SYNOPSIS
    Load settings.json. Missing or invalid values fall back to the defaults.

    .OUTPUTS
    Hashtable with DeleteMode (smart, recycle, permanent), MinAgeDays, ProjectFolders,
    PolicyFolder and LgpoPath.
    #>
    [OutputType([hashtable])]
    param([string]$Path = $SettingsPath)

    $settings = @{
        DeleteMode     = 'smart'
        MinAgeDays     = 30
        ProjectFolders = $null      # $null = not chosen yet, use Get-DefaultProjectFolders
        PolicyFolder   = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'Winsoft\Group Policy'
        LgpoPath       = ''
    }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $settings }
    try { $doc = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json }
    catch { return $settings }
    if ($null -eq $doc) { return $settings }

    $mode = [string](Get-JsonValue $doc 'delete_mode' '')
    if (@('smart', 'recycle', 'permanent') -contains $mode) { $settings.DeleteMode = $mode }
    $age = 0
    if ([int]::TryParse([string](Get-JsonValue $doc 'min_age_days' ''), [ref]$age) -and $age -ge 0 -and $age -le 3650) { $settings.MinAgeDays = $age }
    if ($doc.PSObject.Properties['project_folders'] -and $null -ne $doc.project_folders) {
        $settings.ProjectFolders = [string[]]@($doc.project_folders | Where-Object { $_ })
    }
    $settings.PolicyFolder = [string](Get-JsonValue $doc 'policy_folder' $settings.PolicyFolder)
    $settings.LgpoPath     = [string](Get-JsonValue $doc 'lgpo_path' '')
    return $settings
}

function Save-WinsoftSettings {
    param([Parameter(Mandatory)][hashtable]$Settings, [string]$Path = $SettingsPath)
    $doc = [ordered]@{
        schema_version  = 1
        delete_mode     = $Settings.DeleteMode
        min_age_days    = $Settings.MinAgeDays
        project_folders = $Settings.ProjectFolders
        policy_folder   = $Settings.PolicyFolder
        lgpo_path       = $Settings.LgpoPath
    }
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { $null = New-Item -ItemType Directory -Path $dir -Force -ErrorAction Stop }
    ConvertTo-Json -InputObject $doc -Depth 4 | Set-Content -LiteralPath $Path -Encoding UTF8 -ErrorAction Stop
}

function Get-DefaultProjectFolders {
    # Usual places for code: in the user profile, and in the root of every fixed drive
    $candidates = New-Object System.Collections.Generic.List[string]
    foreach ($n in @('source\repos', 'Projects', 'repos', 'dev', 'code', 'src', 'GitHub', 'Documents\GitHub', 'Documents\Projects')) {
        $candidates.Add((Join-Path $env:USERPROFILE $n))
    }
    foreach ($d in [IO.DriveInfo]::GetDrives()) {
        if ($d.DriveType -ne [IO.DriveType]::Fixed) { continue }
        foreach ($n in @('Projects', 'repos', 'dev', 'code', 'src', 'GitHub')) { $candidates.Add($d.Name + $n) }
    }
    return [string[]]@($candidates | Where-Object { [IO.Directory]::Exists($_) } | Select-Object -Unique)
}
# ==============================================================================
# Bootstrap.ps1 - find or install winget, Chocolatey and Scoop
# Ensure-WingetInstalled is also copied, as text, into every generated install
# script, so it must not call any other function from this project.
# ==============================================================================

function Ensure-WingetInstalled {
    # The Invoke-WebRequest progress bar makes large downloads very slow on PS 5.1
    $ProgressPreference = 'SilentlyContinue'
    $appsDir = Join-Path $env:LOCALAPPDATA "Microsoft\WindowsApps"

    # 1. Check PATH and the standard WindowsApps location
    if (-not (Get-Command winget.exe -ErrorAction SilentlyContinue) -and (Test-Path (Join-Path $appsDir "winget.exe"))) {
        if (($env:PATH -split ';') -notcontains $appsDir) { $env:PATH += ";$appsDir" }
    }
    if (Get-Command winget.exe -ErrorAction SilentlyContinue) { return $true }

    Write-Host "[!] winget was not found on this system. Starting automatic installation..." -ForegroundColor Yellow

    # 2. Fast path: register an already staged AppInstaller package
    try {
        Add-AppxPackage -RegisterByFamilyName -MainPackage Microsoft.DesktopAppInstaller_8wekyb3d8bbwe -ErrorAction Stop
        Start-Sleep -Seconds 2
        if (($env:PATH -split ';') -notcontains $appsDir) { $env:PATH += ";$appsDir" }
        if (Get-Command winget.exe -ErrorAction SilentlyContinue) {
            Write-Host "[+] winget registered successfully!" -ForegroundColor Green
            return $true
        }
    } catch {
        Write-Host "[*] AppInstaller not pre-staged. Downloading official dependencies and MSIX bundle..." -ForegroundColor Cyan
    }

    # 3. Full download and install
    $tempDir = Join-Path $env:TEMP ("WingetBootstrap_" + [guid]::NewGuid().ToString('N'))
    try {
        # Add TLS 1.2 without removing protocols that are already enabled
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        New-Item -ItemType Directory -Path $tempDir -Force | Out-Null

        # Native OS architecture: also right for 32-bit PowerShell on 64-bit Windows, and for ARM64
        $nativeArch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
        $arch = switch ($nativeArch) {
            'ARM64' { 'arm64' }
            'AMD64' { 'x64' }
            default { 'x86' }
        }
        Write-Host "    -> Architecture: $arch" -ForegroundColor Gray

        # Latest release from GitHub. The API allows 60 unauthenticated calls per hour per
        # public IP, so a busy office can hit the limit; everything below has a fallback.
        $release = $null
        try {
            Write-Host "    -> Fetching latest winget release from GitHub..." -ForegroundColor Gray
            $release = Invoke-RestMethod -Uri "https://api.github.com/repos/microsoft/winget-cli/releases/latest" -UseBasicParsing -ErrorAction Stop
        } catch {
            Write-Host "    -> GitHub API not available ($($_.Exception.Message)). Using fallbacks." -ForegroundColor Gray
        }

        # 3a. Dependencies: prefer the dependency zip that ships with the same release, so the
        #     VCLibs / UI.Xaml versions always match that winget build.
        $depFiles = @()
        $depAsset = if ($release) { $release.assets | Where-Object { $_.name -like "*Dependencies*.zip" } | Select-Object -First 1 } else { $null }
        if ($depAsset) {
            try {
                $depZip = Join-Path $tempDir "Dependencies.zip"
                $depDir = Join-Path $tempDir "Dependencies"
                Write-Host "    -> Downloading release dependencies ($($depAsset.name))..." -ForegroundColor Gray
                Invoke-WebRequest -Uri $depAsset.browser_download_url -OutFile $depZip -UseBasicParsing -ErrorAction Stop
                Expand-Archive -Path $depZip -DestinationPath $depDir -Force
                $depFiles = @(Get-ChildItem -Path $depDir -Recurse -Include *.appx, *.msix |
                    Where-Object { $_.FullName -match "(?i)[\\/_.]$arch[\\/_.]" })
            } catch {
                Write-Host "    -> Dependency zip failed ($($_.Exception.Message)). Using fallback sources." -ForegroundColor Gray
                $depFiles = @()
            }
        }
        if ($depFiles.Count -eq 0) {
            # Fallback: VCLibs from Microsoft, UI.Xaml 2.8 from NuGet
            $vcLibsPath = Join-Path $tempDir "Microsoft.VCLibs.Desktop.appx"
            Write-Host "    -> Downloading VCLibs Desktop Runtime ($arch)..." -ForegroundColor Gray
            Invoke-WebRequest -Uri "https://aka.ms/Microsoft.VCLibs.$arch.14.00.Desktop.appx" -OutFile $vcLibsPath -UseBasicParsing -ErrorAction Stop
            $depFiles += Get-Item -LiteralPath $vcLibsPath

            $uiXamlZip     = Join-Path $tempDir "Microsoft.UI.Xaml.zip"
            $uiXamlExtract = Join-Path $tempDir "UIXaml"
            Write-Host "    -> Downloading Microsoft.UI.Xaml 2.8..." -ForegroundColor Gray
            Invoke-WebRequest -Uri "https://www.nuget.org/api/v2/package/Microsoft.UI.Xaml/2.8.6" -OutFile $uiXamlZip -UseBasicParsing -ErrorAction Stop
            Expand-Archive -Path $uiXamlZip -DestinationPath $uiXamlExtract -Force
            $uiXamlAppx = Get-ChildItem -Path (Join-Path $uiXamlExtract "tools\AppX\$arch\Release") -Filter "*.appx" -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($uiXamlAppx) { $depFiles += $uiXamlAppx }
        }

        # 3b. The App Installer bundle itself: GitHub asset, else Microsoft's short link
        $bundleUrl = if ($release) { ($release.assets | Where-Object { $_.name -like "*.msixbundle" } | Select-Object -First 1).browser_download_url } else { $null }
        if ([string]::IsNullOrWhiteSpace($bundleUrl)) { $bundleUrl = "https://aka.ms/getwinget" }
        $bundlePath = Join-Path $tempDir "Microsoft.DesktopAppInstaller.msixbundle"
        Write-Host "    -> Downloading App Installer bundle..." -ForegroundColor Gray
        Invoke-WebRequest -Uri $bundleUrl -OutFile $bundlePath -UseBasicParsing -ErrorAction Stop

        # Add-AppxPackage refuses packages that are not validly signed, so a tampered download
        # fails here instead of being installed.
        Write-Host "    -> Installing dependencies and App Installer..." -ForegroundColor Cyan
        foreach ($dep in $depFiles) {
            try {
                Add-AppxPackage -Path $dep.FullName -ErrorAction Stop
            } catch {
                # Usually harmless ("a higher version is already installed"); shown so real failures are visible
                Write-Host "    [~] $($dep.Name): $($_.Exception.Message)" -ForegroundColor DarkYellow
            }
        }
        Add-AppxPackage -Path $bundlePath -ErrorAction Stop

        if (($env:PATH -split ';') -notcontains $appsDir) { $env:PATH += ";$appsDir" }
        if (Get-Command winget.exe -ErrorAction SilentlyContinue) {
            Write-Host "[+] winget installed successfully!" -ForegroundColor Green
            return $true
        }
        Write-Host "[X] App Installer was installed but winget.exe is still not found. Sign out and back in, then retry." -ForegroundColor Red
        return $false
    } catch {
        Write-Host "[X] Failed to install winget automatically: $($_.Exception.Message)" -ForegroundColor Red
        Write-Host "    Please install 'App Installer' from the Microsoft Store manually." -ForegroundColor Yellow
        return $false
    } finally {
        Remove-Item -Path $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# Source text of the function, written into generated install scripts
$BootstrapWingetCode = "function Ensure-WingetInstalled {`r`n$(${function:Ensure-WingetInstalled})`r`n}"

function Get-WingetPath {
    <#
    .SYNOPSIS
    Full path of winget.exe, or $null when it is not installed for this user.
    #>
    $cmd = Get-Command winget.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $candidate = Join-Path $env:LOCALAPPDATA "Microsoft\WindowsApps\winget.exe"
    if (Test-Path -LiteralPath $candidate) { return $candidate }
    return $null
}

function Test-WingetAvailable {
    return [bool](Get-WingetPath)
}

function Get-ChocoRoot {
    # Chocolatey's install folder (machine setting first, then this session, then the default)
    $root = [Environment]::GetEnvironmentVariable('ChocolateyInstall', 'Machine')
    if ([string]::IsNullOrWhiteSpace($root)) { $root = $env:ChocolateyInstall }
    if ([string]::IsNullOrWhiteSpace($root)) { $root = Join-Path $env:ProgramData 'chocolatey' }
    return $root
}

function Test-ChocoAvailable {
    if (Get-Command choco.exe -ErrorAction SilentlyContinue) { return $true }
    return (Test-Path -LiteralPath (Join-Path (Get-ChocoRoot) 'bin\choco.exe'))
}

function Get-ScoopRoot {
    $root = [Environment]::GetEnvironmentVariable('SCOOP', 'User')
    if ([string]::IsNullOrWhiteSpace($root)) { $root = $env:SCOOP }
    if ([string]::IsNullOrWhiteSpace($root)) { $root = Join-Path $env:USERPROFILE 'scoop' }
    return $root
}

function Test-ScoopAvailable {
    if (Get-Command scoop -ErrorAction SilentlyContinue) { return $true }
    return (Test-Path -LiteralPath (Join-Path (Get-ScoopRoot) 'shims\scoop.ps1'))
}

function Ensure-ChocoInstalled {
    <#
    .SYNOPSIS
    Install Chocolatey if it is missing. Must run in an administrator PowerShell.
    Returns $true when choco.exe can be used in this session.
    #>
    $root = [Environment]::GetEnvironmentVariable('ChocolateyInstall', 'Machine')
    if ([string]::IsNullOrWhiteSpace($root)) { $root = Join-Path $env:ProgramData 'chocolatey' }
    $chocoExe = Join-Path $root 'bin\choco.exe'

    if (-not (Test-Path -LiteralPath $chocoExe) -and -not (Get-Command choco.exe -ErrorAction SilentlyContinue)) {
        $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        if (-not $isAdmin) {
            Write-Host 'Chocolatey can only be installed from an administrator PowerShell.' -ForegroundColor Red
            return $false
        }
        Write-Host 'Chocolatey is not installed. Installing it from community.chocolatey.org ...' -ForegroundColor Yellow
        # Chocolatey's documented install command, run in a child process so the installer can never close this window
        $installCmd = "Set-ExecutionPolicy Bypass -Scope Process -Force; [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor 3072; iex ((New-Object System.Net.WebClient).DownloadString('https://community.chocolatey.org/install.ps1'))"
        $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($installCmd))
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded

        $root = [Environment]::GetEnvironmentVariable('ChocolateyInstall', 'Machine')
        if ([string]::IsNullOrWhiteSpace($root)) { $root = Join-Path $env:ProgramData 'chocolatey' }
        $chocoExe = Join-Path $root 'bin\choco.exe'
        if (-not (Test-Path -LiteralPath $chocoExe)) {
            Write-Host 'Chocolatey did not install. See the messages above.' -ForegroundColor Red
            return $false
        }
        Write-Host 'Chocolatey installed.' -ForegroundColor Green
    }

    $env:ChocolateyInstall = $root
    $bin = Join-Path $root 'bin'
    if (($env:Path -split ';') -notcontains $bin) { $env:Path += ";$bin" }
    return $true
}

function Ensure-ScoopInstalled {
    <#
    .SYNOPSIS
    Install Scoop for the current user if it is missing. Run it in a normal (not elevated)
    PowerShell when you can; in an administrator window it uses Scoop's -RunAsAdmin option.
    Returns $true when the scoop command can be used in this session.
    #>
    $root = [Environment]::GetEnvironmentVariable('SCOOP', 'User')
    if ([string]::IsNullOrWhiteSpace($root)) { $root = Join-Path $env:USERPROFILE 'scoop' }
    $shims = Join-Path $root 'shims'

    if (-not (Test-Path -LiteralPath (Join-Path $shims 'scoop.ps1')) -and -not (Get-Command scoop -ErrorAction SilentlyContinue)) {
        Write-Host 'Scoop is not installed. Installing it for this user from get.scoop.sh ...' -ForegroundColor Yellow

        # Scoop's commands are PowerShell scripts, so later windows need local scripts allowed.
        # Scoop documents RemoteSigned for the current user. A company Group Policy can still override it.
        $cu = [string](Get-ExecutionPolicy -Scope CurrentUser)
        $lm = [string](Get-ExecutionPolicy -Scope LocalMachine)
        if (@('Restricted', 'AllSigned') -contains $cu -or ($cu -eq 'Undefined' -and @('Restricted', 'AllSigned', 'Undefined') -contains $lm)) {
            try { Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope CurrentUser -Force -ErrorAction Stop } catch {}
            if ([string](Get-ExecutionPolicy -Scope CurrentUser) -eq 'RemoteSigned') {
                Write-Host 'Set the PowerShell execution policy to RemoteSigned for this user, as Scoop needs.' -ForegroundColor Gray
            }
            else {
                Write-Host 'Could not set the execution policy to RemoteSigned; scoop may not run in new windows.' -ForegroundColor Yellow
            }
        }

        $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        $tls = '[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 3072; '
        $installCmd = if ($isAdmin) {
            Write-Host 'This window runs as administrator, so Scoop is installed with -RunAsAdmin.' -ForegroundColor Yellow
            $tls + '& ([scriptblock]::Create((Invoke-RestMethod -Uri https://get.scoop.sh))) -RunAsAdmin'
        } else {
            $tls + 'Invoke-RestMethod -Uri https://get.scoop.sh | Invoke-Expression'
        }
        # Child process, so the installer can never close this window
        $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($installCmd))
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded

        $root = [Environment]::GetEnvironmentVariable('SCOOP', 'User')
        if ([string]::IsNullOrWhiteSpace($root)) { $root = Join-Path $env:USERPROFILE 'scoop' }
        $shims = Join-Path $root 'shims'
        if (-not (Test-Path -LiteralPath (Join-Path $shims 'scoop.ps1'))) {
            Write-Host 'Scoop did not install. See the messages above.' -ForegroundColor Red
            return $false
        }
        Write-Host 'Scoop installed.' -ForegroundColor Green
    }

    if (Test-Path -LiteralPath $shims) {
        if (($env:Path -split ';') -notcontains $shims) { $env:Path += ";$shims" }
    }
    return $true
}

$BootstrapChocoCode = "function Ensure-ChocoInstalled {`r`n$(${function:Ensure-ChocoInstalled})`r`n}"
$BootstrapScoopCode = "function Ensure-ScoopInstalled {`r`n$(${function:Ensure-ScoopInstalled})`r`n}"

# ==============================================================================
# ScriptGen.ps1 - build standalone install scripts
# Needs Common.ps1 and Bootstrap.ps1 to be dot-sourced first.
# ==============================================================================

function Get-InstallScriptContent {
    <#
    .SYNOPSIS
    Build the text of a standalone install script for the selected apps.

    .PARAMETER SelectedList
    Objects with Id, Name, Manager, Source and optional PinVersion.

    .PARAMETER Silent
    Add --silent / --disable-interactivity to winget.
    #>
    [OutputType([string])]
    param(
        [array]$SelectedList,
        [switch]$Silent
    )

    $pipApps    = @($SelectedList | Where-Object { ([string]$_.Manager).ToLower() -eq 'pip' })
    $chocoApps  = @($SelectedList | Where-Object { @('choco', 'chocolatey') -contains ([string]$_.Manager).ToLower() })
    $scoopApps  = @($SelectedList | Where-Object { ([string]$_.Manager).ToLower() -eq 'scoop' })
    $wingetApps = @($SelectedList | Where-Object { @('pip', 'choco', 'chocolatey', 'scoop') -notcontains ([string]$_.Manager).ToLower() })

    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("# Generated by $ScriptName v$ScriptVersion on $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')")
    $lines.Add("# Selected Packages: $($SelectedList.Count) (winget $($wingetApps.Count), pip $($pipApps.Count), Chocolatey $($chocoApps.Count), Scoop $($scoopApps.Count))")
    $lines.Add("#")
    $lines.Add("# Run in a normal PowerShell window: installers that need admin rights ask for it themselves,")
    $lines.Add("# and per-user apps install for the signed-in user. To run everything elevated instead, start")
    $lines.Add("# PowerShell with 'Run as administrator'. Per-user apps then go to the admin account.")
    if ($chocoApps.Count -gt 0) {
        $lines.Add("# Chocolatey apps install in one administrator window (one admin prompt). Chocolatey itself")
        $lines.Add("# is installed first if it is missing.")
    }
    if ($scoopApps.Count -gt 0) {
        $lines.Add("# Scoop apps install for the current user. Scoop itself is installed first if it is missing.")
    }
    $lines.Add("")
    $lines.Add('$ErrorActionPreference = ''Continue''')
    $lines.Add('$ProgressPreference = ''SilentlyContinue''')
    $lines.Add('$runStamp = Get-Date -Format ''yyyyMMdd_HHmmss''')
    $lines.Add('$logPath = Join-Path $env:TEMP ("BatchInstall_{0}.log" -f $runStamp)')
    $lines.Add('try { Start-Transcript -Path $logPath -Append | Out-Null } catch {}')
    $lines.Add("")
    $lines.Add(@'
$results = New-Object System.Collections.Generic.List[object]

# winget exit codes treated as success
# https://github.com/microsoft/winget-cli/blob/master/doc/windows/package-manager/winget/returnCodes.md
$wingetOkCodes = @{}
$wingetOkCodes[0]           = 'Installed'
$wingetOkCodes[-1978335189] = 'Already up to date'          # 0x8A15002B UPDATE_NOT_APPLICABLE
$wingetOkCodes[-1978335135] = 'Already installed'           # 0x8A150061 PACKAGE_ALREADY_INSTALLED
$wingetOkCodes[-1978334963] = 'Already installed'           # 0x8A15010D INSTALL_ALREADY_INSTALLED
$wingetOkCodes[-1978334967] = 'Installed (restart needed)'  # 0x8A150109 INSTALL_REBOOT_REQUIRED_TO_FINISH

# Chocolatey exit codes treated as success
$chocoOkCodes = @{}
$chocoOkCodes[0]    = 'Installed'
$chocoOkCodes[1641] = 'Installed (restart started)'
$chocoOkCodes[3010] = 'Installed (restart needed)'

function Update-SessionPath {
    # Reload PATH so tools installed earlier in this run (for example Python) can be found
    $machine = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $user    = [Environment]::GetEnvironmentVariable('Path', 'User')
    $env:Path = (@($machine, $user) | Where-Object { $_ }) -join ';'
    $appsDir = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps'
    if (($env:Path -split ';') -notcontains $appsDir) { $env:Path += ";$appsDir" }
}

function Invoke-Pip {
    param([string[]]$PipArgs)
    $py = Get-Command py.exe -ErrorAction SilentlyContinue
    $python = Get-Command python.exe -ErrorAction SilentlyContinue |
        Where-Object { $_.Source -notlike '*\WindowsApps\*' } |   # skip the Store alias stub
        Select-Object -First 1
    if ($py)         { & $py.Source -m pip @PipArgs }
    elseif ($python) { & $python.Source -m pip @PipArgs }
    else { throw 'Python was not found (py.exe or python.exe). Install Python first.' }
}

function Write-StepHeader {
    param([string]$Name, [string]$Id)
    Write-Host '==========================================' -ForegroundColor Cyan
    Write-Host ('Installing: {0} ({1})' -f $Name, $Id) -ForegroundColor Yellow
}

function Add-StepResult {
    param(
        [string]$Name,
        [string]$Id,
        [AllowNull()]$Code,
        [switch]$IsWinget,
        [switch]$IsChoco,
        [string]$Reason
    )
    $c = if ($null -eq $Code) { 0 } else { [int]$Code }
    if ($Reason) { $status = $Reason; $ok = $false }
    elseif ($IsWinget -and $wingetOkCodes.ContainsKey($c)) { $status = $wingetOkCodes[$c]; $ok = $true }
    elseif ($IsChoco -and $chocoOkCodes.ContainsKey($c)) { $status = $chocoOkCodes[$c]; $ok = $true }
    elseif ($c -eq 0) { $status = 'Installed'; $ok = $true }
    else { $status = ('Failed (exit {0} / 0x{1:X8})' -f $c, $c); $ok = $false }

    $color = if ($ok) { 'Green' } else { 'Red' }
    Write-Host ('    -> {0}' -f $status) -ForegroundColor $color
    $results.Add([PSCustomObject]@{ Name = $Name; Id = $Id; Result = $status; Ok = $ok })
}
'@)
    $lines.Add("")

    # Skip anything with an unsafe ID before it reaches the script
    $safe = {
        param($List)
        foreach ($app in $List) {
            if (Test-PackageIdSafe $app.Id) { $app }
            else { $lines.Add("Write-Host $(ConvertTo-PsSingleQuoted ('Skipped package with unsafe ID: ' + $app.Id)) -ForegroundColor Red") }
        }
    }
    $wingetApps = @(& $safe $wingetApps)
    $pipApps    = @(& $safe $pipApps)
    $chocoApps  = @(& $safe $chocoApps)
    $scoopApps  = @(& $safe $scoopApps)

    # --- 1. winget / msstore first, so pip, Chocolatey and Scoop can use tools installed by winget
    if ($wingetApps.Count -gt 0) {
        $lines.Add('# ---------------- winget ----------------')
        $lines.Add($BootstrapWingetCode)
        $lines.Add("")
        $lines.Add('$wingetReady = Ensure-WingetInstalled')
        $lines.Add('if (-not $wingetReady) {')
        $lines.Add('    Write-Host ''winget is not available, so the winget apps in this list are marked as failed.'' -ForegroundColor Red')
        $lines.Add('    # A function wins over the missing winget.exe, so each winget line below just records a failure')
        $lines.Add('    function winget { $global:LASTEXITCODE = -1; Write-Host ''    Skipped: winget is not available.'' -ForegroundColor Red }')
        $lines.Add('}')
        $lines.Add("")
        foreach ($app in $wingetApps) {
            $nameLit = ConvertTo-PsSingleQuoted $app.Name
            $idLit   = ConvertTo-PsSingleQuoted $app.Id
            $src = ([string]$app.Source).ToLower()
            $sourceName = if ($src -eq "msstore") { "msstore" } else { "winget" }
            $silentFlag = if ($Silent) { " --silent --disable-interactivity" } else { "" }
            $pin = [string]$app.PinVersion
            $versionFlag = if ($pin -and (Test-PackageIdSafe $pin)) { " --version $(ConvertTo-PsSingleQuoted $pin)" } else { "" }
            $lines.Add("Write-StepHeader -Name $nameLit -Id $idLit")
            # winget runs as a top-level statement so its progress bar draws straight to the console
            $lines.Add('$global:LASTEXITCODE = 0')
            $lines.Add("winget install --id $idLit --exact --source $sourceName$versionFlag$silentFlag --accept-package-agreements --accept-source-agreements")
            $lines.Add("Add-StepResult -Name $nameLit -Id $idLit -Code `$LASTEXITCODE -IsWinget")
            $lines.Add("")
        }
    }

    # --- 2. pip
    if ($pipApps.Count -gt 0) {
        $lines.Add('# ---------------- pip ----------------')
        foreach ($app in $pipApps) {
            $nameLit = ConvertTo-PsSingleQuoted $app.Name
            $idLit   = ConvertTo-PsSingleQuoted $app.Id
            $pin = [string]$app.PinVersion
            $spec = if ($pin -and (Test-PackageIdSafe $pin)) { ConvertTo-PsSingleQuoted ("{0}=={1}" -f $app.Id, $pin) } else { $idLit }
            $lines.Add("Write-StepHeader -Name $nameLit -Id $idLit")
            $lines.Add('$stepCode = 0')
            $lines.Add("try { Update-SessionPath; `$global:LASTEXITCODE = 0; Invoke-Pip -PipArgs @('install', '--upgrade', '--disable-pip-version-check', $spec); `$stepCode = `$LASTEXITCODE }")
            $lines.Add("catch { Write-Host ('    [X] ' + `$_.Exception.Message) -ForegroundColor Red; `$stepCode = -1 }")
            $lines.Add("Add-StepResult -Name $nameLit -Id $idLit -Code `$stepCode")
            $lines.Add("")
        }
    }

    # --- 3. Chocolatey: needs admin rights, so all Chocolatey apps run in ONE elevated child window
    if ($chocoApps.Count -gt 0) {
        $lines.Add('# ---------------- Chocolatey ----------------')
        $lines.Add('$chocoPackages = @(')
        foreach ($app in $chocoApps) {
            $pin = [string]$app.PinVersion
            $pinLit = if ($pin -and (Test-PackageIdSafe $pin)) { ConvertTo-PsSingleQuoted $pin } else { "''" }
            $lines.Add("    [PSCustomObject]@{ Name = $(ConvertTo-PsSingleQuoted $app.Name); Id = $(ConvertTo-PsSingleQuoted $app.Id); Version = $pinLit }")
        }
        $lines.Add(')')
        $lines.Add('')
        $lines.Add('$chocoWorkerCode = @''')
        # param() has to be the first statement of a script, so it comes before the function
        $lines.Add('param([string]$ListPath, [string]$ResultPath, [string]$LogPath)')
        $lines.Add($BootstrapChocoCode)
        $lines.Add($ChocoWorkerTemplate)
        $lines.Add('''@')
        $lines.Add(@'

Write-Host '==========================================' -ForegroundColor Cyan
Write-Host ('Chocolatey: installing {0} package(s) in an administrator window ...' -f $chocoPackages.Count) -ForegroundColor Yellow
$chocoDir     = Join-Path $env:TEMP ('BatchInstall_choco_{0}' -f $runStamp)
$null         = New-Item -ItemType Directory -Path $chocoDir -Force
$chocoWorker  = Join-Path $chocoDir 'choco-worker.ps1'
$chocoList    = Join-Path $chocoDir 'packages.json'
$chocoResults = Join-Path $chocoDir 'results.json'
$chocoLog     = Join-Path $chocoDir 'choco.log'
Set-Content -LiteralPath $chocoWorker -Value $chocoWorkerCode -Encoding UTF8
ConvertTo-Json -InputObject @($chocoPackages) | Set-Content -LiteralPath $chocoList -Encoding UTF8

$chocoArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$chocoWorker`"",
               '-ListPath', "`"$chocoList`"", '-ResultPath', "`"$chocoResults`"", '-LogPath', "`"$chocoLog`"")
$isAdminNow = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$chocoStartError = $null
try {
    if ($isAdminNow) { Start-Process powershell.exe -ArgumentList $chocoArgs -NoNewWindow -Wait -ErrorAction Stop }
    else {
        Write-Host '    Approve the administrator prompt to continue. Progress shows in the new window.' -ForegroundColor Gray
        Start-Process powershell.exe -ArgumentList $chocoArgs -Verb RunAs -Wait -ErrorAction Stop
    }
}
catch { $chocoStartError = $_.Exception.Message }

$chocoCodes = @{}
if (Test-Path -LiteralPath $chocoResults) {
    $parsedResults = Get-Content -LiteralPath $chocoResults -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($r in @($parsedResults)) { if ($r.Id) { $chocoCodes[([string]$r.Id).ToLowerInvariant()] = [int]$r.Code } }
}
foreach ($p in $chocoPackages) {
    Write-StepHeader -Name $p.Name -Id $p.Id
    $key = $p.Id.ToLowerInvariant()
    if ($chocoStartError) { Add-StepResult -Name $p.Name -Id $p.Id -Code -1 -Reason 'Not run: the administrator prompt was cancelled' }
    elseif (-not $chocoCodes.ContainsKey($key)) { Add-StepResult -Name $p.Name -Id $p.Id -Code -1 -Reason 'No result: the Chocolatey window closed early' }
    elseif ($chocoCodes[$key] -eq -2) { Add-StepResult -Name $p.Name -Id $p.Id -Code -2 -Reason 'Not run: Chocolatey could not be installed' }
    else { Add-StepResult -Name $p.Name -Id $p.Id -Code $chocoCodes[$key] -IsChoco }
}
if ($chocoStartError) { Write-Host ('    The Chocolatey window did not start: {0}' -f $chocoStartError) -ForegroundColor Red }
if (Test-Path -LiteralPath $chocoLog) { Write-Host ('Chocolatey log: {0}' -f $chocoLog) -ForegroundColor Gray }
'@)
        $lines.Add("")
    }

    # --- 4. Scoop: runs as the current user
    if ($scoopApps.Count -gt 0) {
        $buckets = New-Object System.Collections.Generic.List[string]
        $scoopSpecs = New-Object System.Collections.Generic.List[object]
        foreach ($app in $scoopApps) {
            $spec = [string]$app.Id
            # A bucket comes from "bucket/app" in the ID, or from Source (UniGetUI writes the bucket there)
            $bucket = ''
            if ($spec -match '^([^/]+)/') { $bucket = $Matches[1] }
            else {
                $srcName = [string]$app.Source
                if ($srcName -and @('scoop', 'main') -notcontains $srcName.ToLowerInvariant() -and (Test-PackageIdSafe $srcName)) {
                    $bucket = $srcName.ToLowerInvariant()
                    $spec = "$bucket/$spec"
                }
            }
            if ($bucket -and $bucket -ne 'main' -and -not $buckets.Contains($bucket)) { $buckets.Add($bucket) }
            $pin = [string]$app.PinVersion
            if ($pin -and (Test-PackageIdSafe $pin)) { $spec = "$spec@$pin" }
            $appName = ($spec -replace '^[^/]*/', '') -replace '@.*$', ''
            $scoopSpecs.Add([PSCustomObject]@{ App = $app; Spec = $spec; Folder = $appName })
        }

        $lines.Add('# ---------------- Scoop ----------------')
        $lines.Add($BootstrapScoopCode)
        $lines.Add(@'

Write-Host '==========================================' -ForegroundColor Cyan
Write-Host 'Scoop: checking that Scoop is installed ...' -ForegroundColor Yellow
$scoopReady = Ensure-ScoopInstalled
$scoopRoot = [Environment]::GetEnvironmentVariable('SCOOP', 'User')
if ([string]::IsNullOrWhiteSpace($scoopRoot)) { $scoopRoot = Join-Path $env:USERPROFILE 'scoop' }

function Use-ScoopPath {
    # Update-SessionPath reloads PATH from the registry; keep Scoop's shims in it
    Update-SessionPath
    $shimDir = Join-Path $scoopRoot 'shims'
    if (($env:Path -split ';') -notcontains $shimDir) { $env:Path += ";$shimDir" }
}
'@)
        $bucketLits = @($buckets | ForEach-Object { ConvertTo-PsSingleQuoted $_ }) -join ', '
        $lines.Add("`$scoopBuckets = @($bucketLits)")
        $lines.Add(@'
if ($scoopReady -and $scoopBuckets.Count -gt 0) {
    Use-ScoopPath
    foreach ($b in $scoopBuckets) {
        if (Test-Path -LiteralPath (Join-Path $scoopRoot "buckets\$b")) { continue }
        if (-not (Get-Command git.exe -ErrorAction SilentlyContinue)) {
            Write-Host 'Scoop needs git to add buckets. Installing git with Scoop ...' -ForegroundColor Yellow
            try { scoop install git } catch { Write-Host ('    [X] ' + $_.Exception.Message) -ForegroundColor Red }
            Use-ScoopPath
        }
        Write-Host ('Adding Scoop bucket: {0}' -f $b) -ForegroundColor Yellow
        try { scoop bucket add $b } catch { Write-Host ('    [X] ' + $_.Exception.Message) -ForegroundColor Red }
    }
}
'@)
        $lines.Add("")
        foreach ($s in $scoopSpecs) {
            $nameLit   = ConvertTo-PsSingleQuoted $s.App.Name
            $idLit     = ConvertTo-PsSingleQuoted $s.App.Id
            $specLit   = ConvertTo-PsSingleQuoted $s.Spec
            $folderLit = ConvertTo-PsSingleQuoted $s.Folder
            $lines.Add("Write-StepHeader -Name $nameLit -Id $idLit")
            $lines.Add("if (-not `$scoopReady) { Add-StepResult -Name $nameLit -Id $idLit -Code -2 -Reason 'Not run: Scoop could not be installed' }")
            $lines.Add("else {")
            $lines.Add('    $stepCode = 0')
            $lines.Add("    try { Use-ScoopPath; `$global:LASTEXITCODE = 0; scoop install $specLit; `$stepCode = `$LASTEXITCODE }")
            $lines.Add("    catch { Write-Host ('    [X] ' + `$_.Exception.Message) -ForegroundColor Red; `$stepCode = -1 }")
            # scoop does not always return an exit code, so also check that the app folder exists
            $lines.Add("    if (`$stepCode -eq 0 -and -not (Test-Path -LiteralPath (Join-Path `$scoopRoot ('apps\' + $folderLit + '\current')))) { `$stepCode = 1 }")
            $lines.Add("    Add-StepResult -Name $nameLit -Id $idLit -Code `$stepCode")
            $lines.Add("}")
            $lines.Add("")
        }
    }

    $lines.Add(@'
Write-Host ''
Write-Host '================ SUMMARY ================' -ForegroundColor Cyan
$results | Format-Table Name, Id, Result -AutoSize | Out-String -Width 220 | Write-Host
$failed = @($results | Where-Object { -not $_.Ok })
if ($failed.Count -gt 0) {
    Write-Host ('{0} of {1} package(s) failed. Log: {2}' -f $failed.Count, $results.Count, $logPath) -ForegroundColor Red
} else {
    Write-Host ('All {0} package(s) finished successfully. Log: {1}' -f $results.Count, $logPath) -ForegroundColor Green
}
try { Stop-Transcript | Out-Null } catch {}
'@)
    return ($lines -join "`r`n")
}

# Body of the elevated Chocolatey worker. Its param() line and Ensure-ChocoInstalled are
# put in front of it. It reads the package list from a JSON file and writes one exit code
# per package.
$ChocoWorkerTemplate = @'
$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
try { Start-Transcript -Path $LogPath -Append | Out-Null } catch {}
$host.UI.RawUI.WindowTitle = 'Chocolatey - Batch Installer'

# Windows PowerShell 5.1 passes a JSON array on as one object, so store it before @()
$parsedList = Get-Content -LiteralPath $ListPath -Raw -Encoding UTF8 | ConvertFrom-Json
$packages = @($parsedList)
$out = New-Object System.Collections.Generic.List[object]
$ready = Ensure-ChocoInstalled
foreach ($p in $packages) {
    if (-not $ready) { $out.Add([PSCustomObject]@{ Id = [string]$p.Id; Code = -2 }); continue }
    Write-Host '==========================================' -ForegroundColor Cyan
    Write-Host ('Chocolatey: {0} ({1})' -f $p.Name, $p.Id) -ForegroundColor Yellow
    # -y answers Chocolatey's per-package prompt; the apps were already confirmed in the installer
    $chocoArgs = @('install', [string]$p.Id, '-y', '--no-progress')
    if ($p.Version) { $chocoArgs += @('--version', [string]$p.Version) }
    $global:LASTEXITCODE = 0
    try { & choco.exe @chocoArgs | Out-Host; $code = $LASTEXITCODE }
    catch { Write-Host ('    [X] ' + $_.Exception.Message) -ForegroundColor Red; $code = -1 }
    $out.Add([PSCustomObject]@{ Id = [string]$p.Id; Code = [int]$code })
}
ConvertTo-Json -InputObject @($out.ToArray()) | Set-Content -LiteralPath $ResultPath -Encoding UTF8
try { Stop-Transcript | Out-Null } catch {}
if (@($out | Where-Object { @(0, 1641, 3010) -notcontains $_.Code }).Count -gt 0) {
    Read-Host 'Some Chocolatey packages failed (see above). Press Enter to close this window'
}
'@

# ==============================================================================
# InstalledScan.ps1 - find which packages are installed
# $InstalledScanScript runs in a background runspace, so it must be self-contained.
# ==============================================================================

$InstalledScanScript = {
    param([string]$AppsDir)

    $result = [PSCustomObject]@{
        WingetAvailable = $false
        WingetVersion   = ""
        PipAvailable    = $false
        Ids             = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        Versions        = [System.Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
        ListText        = ""
        ChocoAvailable  = $false
        ChocoVersion    = ""
        ChocoIds        = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        ChocoVersions   = [System.Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
        ScoopAvailable  = $false
        ScoopVersion    = ""
        ScoopIds        = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        ScoopVersions   = [System.Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
    }

    # --- winget: "winget export" gives exact IDs and versions; "winget list" truncates long
    #     IDs when its output is redirected, so it is only a fallback.
    $wingetCmd  = Get-Command winget.exe -ErrorAction SilentlyContinue
    $wingetPath = if ($wingetCmd) { $wingetCmd.Source }
                  elseif (Test-Path (Join-Path $AppsDir "winget.exe")) { Join-Path $AppsDir "winget.exe" }
                  else { $null }

    if ($wingetPath) {
        $result.WingetAvailable = $true
        try { $result.WingetVersion = ((& $wingetPath --version 2>$null) | Out-String).Trim() } catch {}

        $exportFile = Join-Path $env:TEMP ("winget_export_{0}.json" -f [guid]::NewGuid().ToString('N'))
        try {
            & $wingetPath export -o $exportFile --include-versions --accept-source-agreements --disable-interactivity 2>&1 | Out-Null
            if (Test-Path $exportFile) {
                $json = Get-Content -Path $exportFile -Raw -Encoding UTF8 | ConvertFrom-Json
                foreach ($source in @($json.Sources)) {
                    foreach ($pkg in @($source.Packages)) {
                        if (-not $pkg.PackageIdentifier) { continue }
                        $pkgId = [string]$pkg.PackageIdentifier
                        [void]$result.Ids.Add($pkgId)
                        if ($pkg.Version) { $result.Versions[$pkgId] = [string]$pkg.Version }
                    }
                }
            }
        } catch {}
        finally { Remove-Item -Path $exportFile -Force -ErrorAction SilentlyContinue }

        if ($result.Ids.Count -eq 0) {
            try { $result.ListText = (& $wingetPath list --accept-source-agreements --disable-interactivity 2>$null | Out-String) } catch {}
        }
    }

    # --- pip: py launcher first; skip the WindowsApps python.exe stub, which opens the Store
    $pyCmd     = Get-Command py.exe -ErrorAction SilentlyContinue
    $pythonCmd = Get-Command python.exe -ErrorAction SilentlyContinue |
        Where-Object { $_.Source -notlike '*\WindowsApps\*' } | Select-Object -First 1
    $pythonExe = if ($pyCmd) { $pyCmd.Source } elseif ($pythonCmd) { $pythonCmd.Source } else { $null }
    if ($pythonExe) {
        try {
            $pipJson = (& $pythonExe -m pip list --format=json --disable-pip-version-check 2>$null | Out-String)
            if (-not [string]::IsNullOrWhiteSpace($pipJson)) {
                $result.PipAvailable = $true
                # Windows PowerShell 5.1 passes a JSON array on as one object, so store it before @()
                $pipList = $pipJson | ConvertFrom-Json
                foreach ($pkg in @($pipList)) {
                    $n = [string]$pkg.name
                    foreach ($form in @($n, ($n -replace '_', '-'))) {
                        [void]$result.Ids.Add($form)
                        $result.Versions[$form] = [string]$pkg.version
                    }
                }
            }
        } catch {}
    }

    # --- Chocolatey: read lib\<id>\<id>.nuspec from disk, which is much faster than "choco list"
    $chocoRoot = [Environment]::GetEnvironmentVariable('ChocolateyInstall', 'Machine')
    if ([string]::IsNullOrWhiteSpace($chocoRoot)) { $chocoRoot = Join-Path $env:ProgramData 'chocolatey' }
    $chocoExe = Join-Path $chocoRoot 'bin\choco.exe'
    if (Test-Path -LiteralPath $chocoExe) {
        $result.ChocoAvailable = $true
        try { $result.ChocoVersion = [string](Get-Item -LiteralPath $chocoExe).VersionInfo.ProductVersion } catch {}
        $libDir = Join-Path $chocoRoot 'lib'
        if (Test-Path -LiteralPath $libDir) {
            foreach ($dir in @(Get-ChildItem -LiteralPath $libDir -Directory -ErrorAction SilentlyContinue)) {
                [void]$result.ChocoIds.Add($dir.Name)
                $nuspec = Join-Path $dir.FullName ($dir.Name + '.nuspec')
                if (Test-Path -LiteralPath $nuspec) {
                    try {
                        [xml]$spec = Get-Content -LiteralPath $nuspec -Raw -Encoding UTF8
                        $ver = [string]$spec.package.metadata.version
                        if ($ver) { $result.ChocoVersions[$dir.Name] = $ver }
                    } catch {}
                }
            }
        }
    }

    # --- Scoop: apps\<name>\current\manifest.json, for the user install and the global (-g) install
    $userRoot = [Environment]::GetEnvironmentVariable('SCOOP', 'User')
    if ([string]::IsNullOrWhiteSpace($userRoot)) { $userRoot = Join-Path $env:USERPROFILE 'scoop' }
    $globalRoot = [Environment]::GetEnvironmentVariable('SCOOP_GLOBAL', 'Machine')
    if ([string]::IsNullOrWhiteSpace($globalRoot)) { $globalRoot = Join-Path $env:ProgramData 'scoop' }
    if (Test-Path -LiteralPath (Join-Path $userRoot 'shims\scoop.ps1')) { $result.ScoopAvailable = $true }
    foreach ($root in @($userRoot, $globalRoot)) {
        $appsRoot = Join-Path $root 'apps'
        if (-not (Test-Path -LiteralPath $appsRoot)) { continue }
        foreach ($dir in @(Get-ChildItem -LiteralPath $appsRoot -Directory -ErrorAction SilentlyContinue)) {
            $manifest = Join-Path $dir.FullName 'current\manifest.json'
            if (-not (Test-Path -LiteralPath $manifest)) { continue }
            [void]$result.ScoopIds.Add($dir.Name)
            try {
                $m = Get-Content -LiteralPath $manifest -Raw -Encoding UTF8 | ConvertFrom-Json
                if ($m.version) { $result.ScoopVersions[$dir.Name] = [string]$m.version }
            } catch {}
        }
    }
    if ($result.ScoopVersions.ContainsKey('scoop')) { $result.ScoopVersion = $result.ScoopVersions['scoop'] }

    return $result
}

function Resolve-InstallState {
    <#
    .SYNOPSIS
    Decide Installed / Not Installed / Unknown for one app from a scan result.

    .OUTPUTS
    PSCustomObject with Status, Color and Version.
    #>
    param(
        [Parameter(Mandatory)]$App,
        [AllowNull()]$Scan
    )

    $mgr = ([string]$App.Manager).ToLowerInvariant()
    $id  = [string]$App.Id
    $notInstalled = [PSCustomObject]@{ Status = 'Not Installed'; Color = '#6B7280'; Version = '' }
    $unknown      = [PSCustomObject]@{ Status = 'Unknown'; Color = '#B45309'; Version = '' }
    if ($null -eq $Scan) { return $unknown }

    # Chocolatey and Scoop keep their packages in folders, so "manager missing" means "not installed"
    if (@('choco', 'chocolatey') -contains $mgr) {
        if (-not $Scan.ChocoAvailable -or -not $Scan.ChocoIds.Contains($id)) { return $notInstalled }
        $ver = ''
        if ($Scan.ChocoVersions.ContainsKey($id)) { $ver = $Scan.ChocoVersions[$id] }
        return [PSCustomObject]@{ Status = 'Installed'; Color = '#15803D'; Version = $ver }
    }
    if ($mgr -eq 'scoop') {
        $name = ($id -replace '^.*/', '') -replace '@.*$', ''
        if (-not $Scan.ScoopIds.Contains($name)) { return $notInstalled }
        $ver = ''
        if ($Scan.ScoopVersions.ContainsKey($name)) { $ver = $Scan.ScoopVersions[$name] }
        return [PSCustomObject]@{ Status = 'Installed'; Color = '#15803D'; Version = $ver }
    }

    $canCheck = if ($mgr -eq 'pip') { [bool]$Scan.PipAvailable } else { [bool]$Scan.WingetAvailable }
    if (-not $canCheck) {
        # Do not claim "Not Installed" when the package manager could not be asked
        return $unknown
    }

    $found = $Scan.Ids.Contains($id)
    if (-not $found -and -not [string]::IsNullOrWhiteSpace($Scan.ListText)) {
        $found = $Scan.ListText -match "(?im)(?:^|\s)$([regex]::Escape($id))(?:$|\s)"
    }

    if ($found) {
        $ver = ''
        if ($Scan.Versions.ContainsKey($id)) { $ver = $Scan.Versions[$id] }
        return [PSCustomObject]@{ Status = 'Installed'; Color = '#15803D'; Version = $ver }
    }
    return $notInstalled
}

# ==============================================================================
# CleanTypes.ps1 - C# used by the cleanup scan and by the cleanup itself
# Compiled on the first scan, in the background. Windows PowerShell 5.1 compiles with a
# C# 5 compiler, so no newer syntax here. After a change, rename the WinsoftCleanN
# namespace everywhere: a PowerShell session cannot reload a changed type.
#
# File work goes through the Win32 API with \\?\ paths, because node_modules folders often
# pass the 260 character limit. Links and junctions are never followed.
# ==============================================================================

$CleanTypeCode = @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

namespace WinsoftClean1
{
    public class CleanItem : INotifyPropertyChanged
    {
        public event PropertyChangedEventHandler PropertyChanged;
        private void Raise(string n)
        {
            PropertyChangedEventHandler h = PropertyChanged;
            if (h != null) { h(this, new PropertyChangedEventArgs(n)); }
        }

        public string Name { get; set; }
        public string Detail { get; set; }
        public string Category { get; set; }
        public string Action { get; set; }      // contents, folder, docker, pnpm, vhdx
        public string Argument { get; set; }
        public string[] Paths { get; set; }
        public string Level { get; set; }       // Automatic, Reinstall, Check first
        public string Note { get; set; }
        public bool Suggested { get; set; }
        public DateTime LastUsed { get; set; }
        public bool SizeKnown { get; set; }     // false: Size is the file on disk, not what cleaning frees

        private long _size;
        public long Size { get { return _size; } set { _size = value; Raise("Size"); Raise("SizeText"); } }
        public string SizeText { get { return SizeKnown ? Disk.Format(_size) : "up to " + Disk.Format(_size); } }

        private bool _isSelected;
        public bool IsSelected { get { return _isSelected; } set { if (_isSelected != value) { _isSelected = value; Raise("IsSelected"); } } }

        private string _result = "";
        public string Result { get { return _result; } set { _result = value ?? ""; Raise("Result"); Raise("HasResult"); } }
        public bool HasResult { get { return _result.Length > 0; } }

        public string LastUsedText
        {
            get
            {
                if (LastUsed == DateTime.MinValue) { return ""; }
                int days = (int)(DateTime.UtcNow - LastUsed).TotalDays;
                if (days <= 0) { return "Today"; }
                if (days == 1) { return "Yesterday"; }
                if (days < 60) { return days + " days ago"; }
                if (days < 730) { return (days / 30) + " months ago"; }
                return (days / 365) + " years ago";
            }
        }
        public string LevelColor { get { return Level == "Automatic" ? "#15803D" : Level == "Reinstall" ? "#1D4ED8" : "#B45309"; } }
        public string LevelBackground { get { return Level == "Automatic" ? "#DCFCE7" : Level == "Reinstall" ? "#DBEAFE" : "#FEF3C7"; } }
    }

    // Shared between the window and the background work
    public class CleanProgress
    {
        public volatile bool Cancel;
        public volatile string Text = "";
    }

    public class TreeInfo
    {
        public long Bytes;
        public long Files;
        public DateTime Newest = DateTime.MinValue;
    }

    public class DeleteResult
    {
        public long Bytes;
        public int Failed;
        public string Error;
    }

    public struct Entry
    {
        public string Name;
        public bool IsDir;
        public bool IsLink;
        public bool IsReadOnly;
        public long Size;
        public DateTime Written;
    }

    public static class Disk
    {
        private const uint AttrReadOnly = 0x1, AttrDirectory = 0x10, AttrNormal = 0x80, AttrReparse = 0x400;
        private const uint TagSymlink = 0xA000000C, TagMountPoint = 0xA0000003, NameSurrogate = 0x20000000;
        private static readonly IntPtr Invalid = new IntPtr(-1);

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct FindData
        {
            public uint Attributes;
            public System.Runtime.InteropServices.ComTypes.FILETIME Created, Accessed, Written;
            public uint SizeHigh, SizeLow, Reserved0, Reserved1;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string FileName;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 14)] public string ShortName;
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct ShFileOp
        {
            public IntPtr Hwnd;
            public uint Func;
            public IntPtr From;
            public IntPtr To;
            public ushort Flags;
            public int Aborted;
            public IntPtr NameMappings;
            public IntPtr Title;
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr FindFirstFileExW(string name, int infoLevel, out FindData data, int searchOp, IntPtr filter, int flags);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool FindNextFileW(IntPtr h, out FindData data);
        [DllImport("kernel32.dll")] private static extern bool FindClose(IntPtr h);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern bool DeleteFileW(string p);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern bool RemoveDirectoryW(string p);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern bool MoveFileExW(string a, string b, int flags);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern bool SetFileAttributesW(string p, uint a);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern uint GetFileAttributesW(string p);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr CreateFileW(string p, uint access, uint share, IntPtr sec, uint disp, uint flags, IntPtr template);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern uint GetFinalPathNameByHandleW(IntPtr h, StringBuilder sb, uint len, uint flags);
        [DllImport("kernel32.dll")] private static extern bool CloseHandle(IntPtr h);
        [DllImport("shell32.dll", CharSet = CharSet.Unicode)] private static extern int SHFileOperationW(ref ShFileOp op);

        public static string Format(long b)
        {
            if (b < 1024) { return b + " B"; }
            double v = b; string[] u = { "B", "KB", "MB", "GB", "TB" }; int i = 0;
            while (v >= 1024 && i < 4) { v /= 1024; i++; }
            return v.ToString(v >= 100 || i < 2 ? "0" : "0.0", System.Globalization.CultureInfo.InvariantCulture) + " " + u[i];
        }

        public static string Long(string p)
        {
            if (p.StartsWith(@"\\?\")) { return p; }
            if (p.StartsWith(@"\\")) { return @"\\?\UNC\" + p.Substring(2); }
            return @"\\?\" + p;
        }

        public static bool Exists(string p) { return GetFileAttributesW(Long(p)) != 0xFFFFFFFF; }
        public static bool IsDirectory(string p) { uint a = GetFileAttributesW(Long(p)); return a != 0xFFFFFFFF && (a & AttrDirectory) != 0; }
        public static bool IsLink(string p) { uint a = GetFileAttributesW(Long(p)); return a != 0xFFFFFFFF && (a & AttrReparse) != 0; }

        // Entries of one folder. A folder that cannot be opened returns null.
        public static List<Entry> List(string dir)
        {
            FindData d;
            // 1 = FindExInfoBasic (no short names), 2 = FIND_FIRST_EX_LARGE_FETCH
            IntPtr h = FindFirstFileExW(Long(dir).TrimEnd('\\') + @"\*", 1, out d, 0, IntPtr.Zero, 2);
            if (h == Invalid) { return null; }
            List<Entry> list = new List<Entry>();
            try
            {
                do
                {
                    if (d.FileName == "." || d.FileName == "..") { continue; }
                    Entry e = new Entry();
                    e.Name = d.FileName;
                    e.IsDir = (d.Attributes & AttrDirectory) != 0;
                    e.IsReadOnly = (d.Attributes & AttrReadOnly) != 0;
                    // OneDrive and similar mark normal files as reparse points; only real links count
                    e.IsLink = (d.Attributes & AttrReparse) != 0 &&
                        (d.Reserved0 == TagSymlink || d.Reserved0 == TagMountPoint || (d.Reserved0 & NameSurrogate) != 0);
                    e.Size = ((long)d.SizeHigh << 32) | d.SizeLow;
                    long ft = ((long)d.Written.dwHighDateTime << 32) | (uint)d.Written.dwLowDateTime;
                    try { e.Written = DateTime.FromFileTimeUtc(ft); } catch (ArgumentOutOfRangeException) { e.Written = DateTime.MinValue; }
                    list.Add(e);
                } while (FindNextFileW(h, out d));
            }
            finally { FindClose(h); }
            return list;
        }

        public static TreeInfo Measure(string root, CleanProgress progress)
        {
            TreeInfo info = new TreeInfo();
            DateTime now = DateTime.UtcNow;
            Stack<string> todo = new Stack<string>();
            todo.Push(root);
            while (todo.Count > 0 && !progress.Cancel)
            {
                string dir = todo.Pop();
                List<Entry> entries = List(dir);
                if (entries == null) { continue; }
                foreach (Entry e in entries)
                {
                    if (e.IsLink) { continue; }
                    if (e.IsDir) { todo.Push(dir + "\\" + e.Name); continue; }
                    info.Bytes += e.Size;
                    info.Files++;
                    if (e.Written > info.Newest && e.Written <= now) { info.Newest = e.Written; }
                }
            }
            return info;
        }

        // ---- Safety -------------------------------------------------------------------

        // Where a path really is, after junctions, links and subst drives. Null when unknown.
        public static string FinalPath(string p)
        {
            // FILE_FLAG_BACKUP_SEMANTICS opens folders; access 0 only reads metadata
            IntPtr h = CreateFileW(Long(p), 0, 7, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero);
            if (h == Invalid) { return null; }
            try
            {
                StringBuilder sb = new StringBuilder(32768);
                uint n = GetFinalPathNameByHandleW(h, sb, (uint)sb.Capacity, 0);
                if (n == 0 || n >= sb.Capacity) { return null; }
                string r = sb.ToString();
                if (r.StartsWith(@"\\?\UNC\")) { return @"\\" + r.Substring(8); }
                if (r.StartsWith(@"\\?\")) { return r.Substring(4); }
                return r;
            }
            finally { CloseHandle(h); }
        }

        private static bool Under(string path, string parent)
        {
            string a = path.TrimEnd('\\') + "\\", b = parent.TrimEnd('\\') + "\\";
            return a.StartsWith(b, StringComparison.OrdinalIgnoreCase);
        }

        // Null when the folder may be cleaned, otherwise the reason why not.
        // keep: folders that must never be cleaned or lie inside a cleaned folder
        // system: folders that nothing is cleaned in
        public static string WhyUnsafe(string path, string[] keep, string[] system)
        {
            string full;
            try { full = Path.GetFullPath(path); } catch (Exception) { return "The path is not valid"; }
            string real = FinalPath(full);
            if (real == null) { return "The folder could not be opened"; }
            foreach (string p in new string[] { full, real })
            {
                if (p.Length < 4 || p[1] != ':' || p[2] != '\\') { return "Not a folder on a local drive"; }
                foreach (string k in keep) { if (!string.IsNullOrEmpty(k) && Under(k, p)) { return "It holds " + k; } }
                foreach (string s in system) { if (!string.IsNullOrEmpty(s) && Under(p, s)) { return "It is a Windows system folder"; } }
            }
            return null;
        }

        // ---- Deleting -----------------------------------------------------------------

        private static void DeleteTree(string path, DeleteResult r)
        {
            // Two passes over an explicit stack: files first, then folders from the deepest up
            List<string> dirs = new List<string>();
            Stack<string> todo = new Stack<string>();
            todo.Push(path);
            while (todo.Count > 0)
            {
                string dir = todo.Pop();
                dirs.Add(dir);
                List<Entry> entries = List(dir);
                if (entries == null) { r.Failed++; continue; }
                foreach (Entry e in entries)
                {
                    string p = Long(dir + "\\" + e.Name);
                    if (e.IsReadOnly) { SetFileAttributesW(p, AttrNormal); }
                    if (e.IsDir && !e.IsLink) { todo.Push(dir + "\\" + e.Name); continue; }
                    // For a link, this removes the link and leaves its target alone
                    bool ok = e.IsDir ? RemoveDirectoryW(p) : DeleteFileW(p);
                    if (ok) { if (!e.IsLink) { r.Bytes += e.Size; } }
                    else { r.Failed++; if (r.Error == null) { r.Error = LastError(); } }
                }
            }
            for (int i = dirs.Count - 1; i >= 0; i--)
            {
                if (!RemoveDirectoryW(Long(dirs[i])) && r.Failed == 0) { r.Failed++; r.Error = LastError(); }
            }
        }

        private static string LastError() { return new Win32Exception(Marshal.GetLastWin32Error()).Message; }

        // Windows refuses to rename a folder while a program has a file open in it. So a rename
        // is an all-or-nothing "in use" test, done before the first file is deleted.
        private static string SetAside(string path, DeleteResult r)
        {
            string temp = Path.GetDirectoryName(path).TrimEnd('\\') + "\\.winsoft-del-" + Guid.NewGuid().ToString("N").Substring(0, 8);
            if (MoveFileExW(Long(path), Long(temp), 0)) { return temp; }
            r.Failed++;
            r.Error = "In use: " + LastError();
            return null;
        }

        public static DeleteResult DeleteFolder(string path)
        {
            DeleteResult r = new DeleteResult();
            if (IsLink(path)) { r.Failed = 1; r.Error = "It is a link"; return r; }
            string temp = SetAside(path, r);
            if (temp == null) { return r; }
            DeleteTree(temp, r);
            // Give what is left its own name back, so the user finds it where it was
            if (r.Failed > 0 && Exists(temp)) { MoveFileExW(Long(temp), Long(path), 0); }
            return r;
        }

        public static DeleteResult RecycleFolder(string path, IntPtr hwnd, CleanProgress progress)
        {
            DeleteResult r = new DeleteResult();
            if (IsLink(path)) { r.Failed = 1; r.Error = "It is a link"; return r; }
            long bytes = Measure(path, progress).Bytes;
            if (progress.Cancel) { return r; }
            string temp = SetAside(path, r);
            if (temp == null) { return r; }
            if (!MoveFileExW(Long(temp), Long(path), 0)) { r.Failed++; r.Error = "It is now named " + temp + ": " + LastError(); return r; }

            ShFileOp op = new ShFileOp();
            op.Hwnd = hwnd;
            op.Func = 3;    // FO_DELETE
            // ALLOWUNDO | NOCONFIRMATION | SILENT | NOERRORUI | WANTNUKEWARNING: the last one makes
            // Windows ask first when a folder is too big for the Recycle Bin
            op.Flags = 0x0040 | 0x0010 | 0x0004 | 0x0400 | 0x4000;
            op.From = Marshal.StringToHGlobalUni(path + "\0");  // the list ends with two nulls
            int code;
            try { code = SHFileOperationW(ref op); }
            finally { Marshal.FreeHGlobal(op.From); }
            if (!Exists(path)) { r.Bytes = bytes; return r; }
            r.Failed++;
            r.Error = op.Aborted != 0 ? "Cancelled" : "The Recycle Bin did not accept it (code " + code + ")";
            return r;
        }

        // Empty a cache folder but keep the folder itself, which may be a junction to another drive
        public static DeleteResult ClearFolder(string path, bool recycle, IntPtr hwnd, CleanProgress progress)
        {
            DeleteResult total = new DeleteResult();
            List<Entry> entries = List(path);
            if (entries == null) { total.Failed = 1; total.Error = "The folder could not be opened"; return total; }
            foreach (Entry e in entries)
            {
                if (progress.Cancel) { break; }
                string p = path.TrimEnd('\\') + "\\" + e.Name;
                if (e.IsLink) { continue; }
                DeleteResult r = new DeleteResult();
                if (recycle && e.IsDir) { r = RecycleFolder(p, hwnd, progress); }
                else if (e.IsDir) { r = DeleteFolder(p); }
                else
                {
                    if (e.IsReadOnly) { SetFileAttributesW(Long(p), AttrNormal); }
                    if (DeleteFileW(Long(p))) { r.Bytes = e.Size; } else { r.Failed = 1; r.Error = LastError(); }
                }
                total.Bytes += r.Bytes;
                total.Failed += r.Failed;
                if (total.Error == null) { total.Error = r.Error; }
            }
            return total;
        }
    }

    public class ToolResult { public int Code = -1; public string Out = ""; public bool TimedOut; }

    public static class Tool
    {
        // Run a console program without a window. Output is read on other threads, so a full
        // pipe cannot block it, and a program that hangs is stopped after the timeout.
        public static ToolResult Run(string exe, string[] args, int timeoutMs)
        {
            StringBuilder line = new StringBuilder();
            foreach (string a in args)
            {
                if (a.IndexOf('"') >= 0) { throw new ArgumentException("Quote in argument"); }
                if (line.Length > 0) { line.Append(' '); }
                line.Append('"').Append(a.EndsWith("\\") ? a + "\\" : a).Append('"');
            }
            ProcessStartInfo si = new ProcessStartInfo(exe, line.ToString());
            si.UseShellExecute = false; si.CreateNoWindow = true;
            si.RedirectStandardOutput = true; si.RedirectStandardError = true;
            si.StandardOutputEncoding = Encoding.UTF8;
            si.EnvironmentVariables["GIT_OPTIONAL_LOCKS"] = "0";
            si.EnvironmentVariables["WSL_UTF8"] = "1";
            ToolResult r = new ToolResult();
            StringBuilder o = new StringBuilder();
            using (Process p = new Process())
            {
                p.StartInfo = si;
                p.OutputDataReceived += delegate(object s, DataReceivedEventArgs e) { if (e.Data != null) { lock (o) { o.Append(e.Data).Append('\n'); } } };
                p.ErrorDataReceived += delegate(object s, DataReceivedEventArgs e) { };
                p.Start();
                p.BeginOutputReadLine(); p.BeginErrorReadLine();
                if (!p.WaitForExit(timeoutMs)) { r.TimedOut = true; try { p.Kill(); } catch (Exception) { } return r; }
                p.WaitForExit();    // flushes the output handlers
                r.Code = p.ExitCode;
            }
            lock (o) { r.Out = o.ToString(); }
            return r;
        }
    }

    public class Artifact
    {
        public string Kind;
        public string Path;
        public string Project;
        public bool InGit;          // the project folder has a .git
        public bool NeedsGit;       // only offered when Git ignores the folder (dist, build, bin...)
        public bool HasManifest = true;
    }

    // Walks project folders and finds what builds and package managers left behind
    public class ProjectWalker
    {
        private class Node { public string Path; public string Project; public bool InGit; public int Depth; }

        public readonly List<Artifact> Found = new List<Artifact>();
        public readonly Dictionary<string, DateTime> Newest = new Dictionary<string, DateTime>(StringComparer.OrdinalIgnoreCase);

        private static HashSet<string> Set(string names)
        {
            return new HashSet<string>(names.Split(' '), StringComparer.OrdinalIgnoreCase);
        }
        private static readonly HashSet<string> Skip = Set(".git .hg .svn $RECYCLE.BIN Windows ProgramData AppData");
        private static readonly HashSet<string> SkipSpaced = new HashSet<string>(
            new string[] { "System Volume Information", "Program Files", "Program Files (x86)" }, StringComparer.OrdinalIgnoreCase);
        private static readonly HashSet<string> Markers = Set("package.json pyproject.toml setup.py requirements.txt Pipfile Cargo.toml go.mod pom.xml build.gradle build.gradle.kts pubspec.yaml composer.json");
        private static readonly HashSet<string> PyCaches = Set("__pycache__ .pytest_cache .mypy_cache .ruff_cache");
        private static readonly HashSet<string> WebCaches = Set(".next .nuxt .svelte-kit .turbo .parcel-cache .angular .astro");
        private static readonly HashSet<string> Outputs = Set("dist build out coverage");
        private static readonly HashSet<string> PyManifests = Set("pyproject.toml requirements.txt setup.py Pipfile environment.yml");

        private static bool HasAny(HashSet<string> files, params string[] names)
        {
            foreach (string n in names) { if (files.Contains(n)) { return true; } }
            return false;
        }

        private static Artifact Classify(string dir, string name, HashSet<string> files, bool dotnet)
        {
            Artifact a = new Artifact();
            a.Path = dir + "\\" + name;
            string n = name.ToLowerInvariant();
            bool node = files.Contains("package.json");
            bool gradle = HasAny(files, "build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts");
            if (n.StartsWith(".winsoft-del-")) { a.Kind = "Unfinished cleanup"; return a; }
            if (n == "node_modules" && node) { a.Kind = "node_modules"; return a; }
            if ((n == ".venv" || n == "venv" || n == "env") && Disk.Exists(a.Path + "\\pyvenv.cfg"))
            {
                a.Kind = "Python environment";
                a.HasManifest = false;
                foreach (string f in files) { if (PyManifests.Contains(f) || f.StartsWith("requirements", StringComparison.OrdinalIgnoreCase)) { a.HasManifest = true; } }
                return a;
            }
            if (PyCaches.Contains(n)) { a.Kind = "Python caches"; return a; }
            if ((n == ".tox" && HasAny(files, "tox.ini", "pyproject.toml", "setup.cfg")) || (n == ".nox" && files.Contains("noxfile.py")))
            { a.Kind = "Python test environments"; return a; }
            if (n == "target" && files.Contains("Cargo.toml")) { a.Kind = "Rust build (target)"; return a; }
            if (n == "target" && files.Contains("pom.xml")) { a.Kind = "Maven build (target)"; a.NeedsGit = true; return a; }
            if (n == ".gradle" && gradle) { a.Kind = "Gradle project cache"; return a; }
            if (n == ".dart_tool" && files.Contains("pubspec.yaml")) { a.Kind = "Dart tool cache"; return a; }
            if (WebCaches.Contains(n) && node) { a.Kind = "Web framework cache"; return a; }
            if ((n == "obj" || n == "bin") && dotnet) { a.Kind = ".NET build (bin, obj)"; a.NeedsGit = true; return a; }
            if (Outputs.Contains(n) && (node || gradle || HasAny(files, "pyproject.toml", "setup.py", "pubspec.yaml")))
            { a.Kind = "Build output"; a.NeedsGit = true; return a; }
            return null;
        }

        public void Walk(string root, CleanProgress progress)
        {
            DateTime now = DateTime.UtcNow;
            Stack<Node> todo = new Stack<Node>();
            Node first = new Node();
            first.Path = root.TrimEnd('\\');
            todo.Push(first);
            while (todo.Count > 0 && !progress.Cancel)
            {
                Node node = todo.Pop();
                List<Entry> entries = Disk.List(node.Path);
                if (entries == null) { continue; }
                HashSet<string> files = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                bool git = false, marker = false, dotnet = false;
                DateTime newest = DateTime.MinValue;
                foreach (Entry e in entries)
                {
                    if (e.Name.Equals(".git", StringComparison.OrdinalIgnoreCase)) { git = true; }
                    if (e.IsDir) { continue; }
                    files.Add(e.Name);
                    if (Markers.Contains(e.Name)) { marker = true; }
                    if (e.Name.EndsWith("proj", StringComparison.OrdinalIgnoreCase) &&
                        (e.Name.EndsWith(".csproj", StringComparison.OrdinalIgnoreCase) || e.Name.EndsWith(".fsproj", StringComparison.OrdinalIgnoreCase) ||
                         e.Name.EndsWith(".vbproj", StringComparison.OrdinalIgnoreCase))) { dotnet = true; marker = true; }
                    if (e.Written > newest && e.Written <= now) { newest = e.Written; }
                }
                if (git) { node.Project = node.Path; node.InGit = true; }
                else if (node.Project == null && marker) { node.Project = node.Path; }
                if (node.Project != null)
                {
                    progress.Text = node.Project;
                    DateTime seen;
                    if (!Newest.TryGetValue(node.Project, out seen) || newest > seen) { Newest[node.Project] = newest; }
                }

                foreach (Entry e in entries)
                {
                    if (!e.IsDir || e.IsLink || Skip.Contains(e.Name) || SkipSpaced.Contains(e.Name)) { continue; }
                    Artifact a = Classify(node.Path, e.Name, files, dotnet);
                    if (a != null)
                    {
                        a.Project = node.Project ?? node.Path;
                        a.InGit = node.InGit;
                        // Outside Git nobody can say whether dist or bin is generated, so leave it alone
                        if (!a.NeedsGit || a.InGit) { Found.Add(a); continue; }
                    }
                    if (node.Depth >= 24) { continue; }
                    // A node_modules or venv without its marker file is still not worth walking
                    if (e.Name.Equals("node_modules", StringComparison.OrdinalIgnoreCase) || e.Name.Equals("site-packages", StringComparison.OrdinalIgnoreCase)) { continue; }
                    Node child = new Node();
                    child.Path = node.Path + "\\" + e.Name; child.Project = node.Project; child.InGit = node.InGit; child.Depth = node.Depth + 1;
                    todo.Push(child);
                }
            }
        }
    }
}
'@
# ==============================================================================
# CleanRules.ps1 - which caches the cleanup knows
#
# Fields: Name, Category, Level, Note, Path, and optionally
#   Env / EnvSub  environment variable that moves the cache, and the part below it
#   Proof         names that must exist in a folder that came from Env, in case the variable
#                 points at something that is not a cache (wildcards allowed)
#   Sub           clean only these folders below the base (wildcards allowed)
#   Each          list every matching Sub folder as its own row
# Level: Automatic   the tool fetches or rebuilds it by itself; ticked by default
#        Reinstall   comes back only after an install or download command
#        Check first may hold something that exists nowhere else
# ==============================================================================

$CleanRules = @(
    # --- Package caches
    @{ Name = 'uv cache'; Category = 'Package caches'; Level = 'Automatic'; Env = 'UV_CACHE_DIR'; Proof = @('CACHEDIR.TAG'); Path = '%LOCALAPPDATA%\uv\cache'
       Note = 'Packages are downloaded again when needed. Files that a .venv on the same drive still uses stay on disk, so less space may be freed.' }
    @{ Name = 'pip cache'; Category = 'Package caches'; Level = 'Automatic'; Env = 'PIP_CACHE_DIR'; Path = '%LOCALAPPDATA%\pip\cache'; Sub = @('http', 'http-v2', 'wheels', 'selfcheck'); Note = 'Packages are downloaded again when needed.' }
    @{ Name = 'Poetry cache'; Category = 'Package caches'; Level = 'Automatic'; Env = 'POETRY_CACHE_DIR'; Path = '%LOCALAPPDATA%\pypoetry\Cache'; Sub = @('cache', 'artifacts'); Note = 'Virtual environments made by Poetry are kept.' }
    @{ Name = 'pre-commit hooks'; Category = 'Package caches'; Level = 'Automatic'; Env = 'PRE_COMMIT_HOME'; Proof = @('db.db'); Path = '%USERPROFILE%\.cache\pre-commit'; Note = 'Hooks are installed again on the next commit, which needs internet.' }
    @{ Name = 'npm cache'; Category = 'Package caches'; Level = 'Automatic'; Env = 'npm_config_cache'; Path = '%LOCALAPPDATA%\npm-cache'; Sub = @('_cacache', '_logs'); Note = 'Packages are downloaded again when needed.' }
    @{ Name = 'npx packages'; Category = 'Package caches'; Level = 'Reinstall'; Env = 'npm_config_cache'; Path = '%LOCALAPPDATA%\npm-cache'; Sub = @('_npx'); Note = 'Tools started with npx, including MCP servers. Close programs that use them first; npx downloads them again.' }
    @{ Name = 'Yarn cache'; Category = 'Package caches'; Level = 'Automatic'; Path = '%LOCALAPPDATA%\Yarn'; Sub = @('Cache', 'Berry\cache'); Note = 'Packages are downloaded again when needed.' }
    @{ Name = 'pnpm metadata cache'; Category = 'Package caches'; Level = 'Automatic'; Path = '%LOCALAPPDATA%\pnpm-cache'; Note = 'Package information is downloaded again when needed.' }
    @{ Name = 'Bun cache'; Category = 'Package caches'; Level = 'Automatic'; Env = 'BUN_INSTALL_CACHE_DIR'; Proof = @('*@*'); Path = '%USERPROFILE%\.bun\install\cache'; Note = 'Packages are downloaded again when needed.' }
    @{ Name = 'Deno cache'; Category = 'Package caches'; Level = 'Automatic'; Env = 'DENO_DIR'; Path = '%LOCALAPPDATA%\deno'; Sub = @('deps', 'gen', 'npm', 'remote'); Note = 'Modules are downloaded again when needed. Saved local storage is kept.' }
    @{ Name = 'Cargo registry and git checkouts'; Category = 'Package caches'; Level = 'Automatic'; Env = 'CARGO_HOME'; Path = '%USERPROFILE%\.cargo'; Sub = @('registry\cache', 'registry\src', 'git\checkouts', 'git\db'); Note = 'Crates are downloaded again on the next build. Installed programs are kept.' }
    @{ Name = 'sccache'; Category = 'Package caches'; Level = 'Automatic'; Path = '%LOCALAPPDATA%\Mozilla\sccache\cache'; Note = 'The next build is slower.' }
    @{ Name = 'Go build cache'; Category = 'Package caches'; Level = 'Automatic'; Env = 'GOCACHE'; Path = '%LOCALAPPDATA%\go-build'; Sub = @('[0-9a-f][0-9a-f]', 'fuzz'); Note = 'The next build is slower.' }
    @{ Name = 'Go modules'; Category = 'Package caches'; Level = 'Automatic'; Env = 'GOPATH'; EnvSub = 'pkg\mod'; Path = '%USERPROFILE%\go\pkg\mod'; Note = 'Modules are downloaded again on the next build.' }
    @{ Name = 'Gradle caches'; Category = 'Package caches'; Level = 'Automatic'; Env = 'GRADLE_USER_HOME'; Path = '%USERPROFILE%\.gradle'; Sub = @('caches', 'wrapper\dists'); Note = 'Gradle and its dependencies are downloaded again on the next build.' }
    @{ Name = 'Maven repository'; Category = 'Package caches'; Level = 'Check first'; Path = '%USERPROFILE%\.m2\repository'; Note = 'Downloads come back by themselves, but packages you made with "mvn install" exist only here.' }
    @{ Name = 'NuGet packages'; Category = 'Package caches'; Level = 'Automatic'; Env = 'NUGET_PACKAGES'; Proof = @('*\*\*.nupkg.metadata'); Path = '%USERPROFILE%\.nuget\packages'; Note = 'Packages are restored on the next build.' }
    @{ Name = 'NuGet download cache'; Category = 'Package caches'; Level = 'Automatic'; Path = '%LOCALAPPDATA%\NuGet'; Sub = @('v3-cache', 'plugins-cache'); Note = 'Packages are downloaded again when needed.' }
    @{ Name = 'Composer cache'; Category = 'Package caches'; Level = 'Automatic'; Env = 'COMPOSER_CACHE_DIR'; Path = '%LOCALAPPDATA%\Composer'; Sub = @('files', 'repo', 'vcs'); Note = 'Packages are downloaded again when needed.' }
    @{ Name = 'Dart and Flutter packages'; Category = 'Package caches'; Level = 'Reinstall'; Env = 'PUB_CACHE'; Path = '%LOCALAPPDATA%\Pub\Cache'; Sub = @('hosted', 'git'); Note = 'Run "flutter pub get" or "dart pub get" in each project afterwards.' }
    @{ Name = 'vcpkg binary cache'; Category = 'Package caches'; Level = 'Automatic'; Path = '%LOCALAPPDATA%\vcpkg\archives'; Note = 'Libraries are compiled again when needed, which can take long.' }
    @{ Name = 'Scoop downloads'; Category = 'Package caches'; Level = 'Automatic'; Env = 'SCOOP'; EnvSub = 'cache'; Path = '%USERPROFILE%\scoop\cache'; Note = 'Installers of apps that are already installed.' }
    @{ Name = 'Chocolatey downloads'; Category = 'Package caches'; Level = 'Automatic'; Path = '%TEMP%\chocolatey'; Note = 'Installers of apps that are already installed.' }
    @{ Name = 'winget downloads'; Category = 'Package caches'; Level = 'Automatic'; Path = '%TEMP%\WinGet'; Note = 'Installers of apps that are already installed.' }

    # --- Editors and AI
    @{ Name = 'VS Code cache'; Category = 'Editors and AI'; Level = 'Automatic'; Path = '%APPDATA%\Code'; Sub = @('Cache', 'CachedData', 'CachedExtensionVSIXs', 'Code Cache', 'GPUCache', 'Service Worker\CacheStorage', 'logs'); Note = 'Settings, extensions and unsaved files are kept. Close VS Code first.' }
    @{ Name = 'VS Code Insiders cache'; Category = 'Editors and AI'; Level = 'Automatic'; Path = '%APPDATA%\Code - Insiders'; Sub = @('Cache', 'CachedData', 'CachedExtensionVSIXs', 'Code Cache', 'GPUCache', 'Service Worker\CacheStorage', 'logs'); Note = 'Settings, extensions and unsaved files are kept. Close VS Code first.' }
    @{ Name = 'Cursor cache'; Category = 'Editors and AI'; Level = 'Automatic'; Path = '%APPDATA%\Cursor'; Sub = @('Cache', 'CachedData', 'CachedExtensionVSIXs', 'Code Cache', 'GPUCache', 'Service Worker\CacheStorage', 'logs'); Note = 'Settings, extensions and chats are kept. Close Cursor first.' }
    @{ Name = 'VS Code C++ index'; Category = 'Editors and AI'; Level = 'Automatic'; Path = '%LOCALAPPDATA%\Microsoft\vscode-cpptools\ipch'; Note = 'IntelliSense builds it again.' }
    @{ Name = 'JetBrains caches'; Category = 'Editors and AI'; Level = 'Automatic'; Path = '%LOCALAPPDATA%\JetBrains'; Sub = @('*\caches', '*\index', '*\log', '*\tmp'); Note = 'The IDE indexes projects again. Settings and Local History are kept. Close the IDE first.' }
    @{ Name = 'Electron downloads'; Category = 'Editors and AI'; Level = 'Automatic'; Path = '%LOCALAPPDATA%'; Sub = @('electron\Cache', 'electron-builder\Cache'); Note = 'Downloaded again on the next install or build.' }
    @{ Name = 'Playwright browsers'; Category = 'Editors and AI'; Level = 'Reinstall'; Env = 'PLAYWRIGHT_BROWSERS_PATH'; Path = '%LOCALAPPDATA%\ms-playwright'; Sub = @('chromium*', 'firefox*', 'webkit*', 'ffmpeg*', 'winldd*'); Note = 'Run "playwright install" afterwards.' }
    @{ Name = 'Puppeteer browsers'; Category = 'Editors and AI'; Level = 'Reinstall'; Env = 'PUPPETEER_CACHE_DIR'; Path = '%USERPROFILE%\.cache\puppeteer'; Sub = @('chrome*', 'firefox*'); Note = 'Run "npx puppeteer browsers install" afterwards.' }
    @{ Name = 'Cypress'; Category = 'Editors and AI'; Level = 'Reinstall'; Path = '%LOCALAPPDATA%\Cypress\Cache'; Note = 'Run "npx cypress install" afterwards.' }
    @{ Name = 'Hugging Face'; Category = 'Editors and AI'; Level = 'Reinstall'; Env = 'HF_HOME'; Path = '%USERPROFILE%\.cache\huggingface'; Sub = @('hub\models--*', 'hub\datasets--*', 'hub\spaces--*'); Each = $true; Note = 'Downloaded again the next time code asks for it. Gated models need access again.' }
    @{ Name = 'Hugging Face transfer cache'; Category = 'Editors and AI'; Level = 'Automatic'; Env = 'HF_HOME'; Path = '%USERPROFILE%\.cache\huggingface'; Sub = @('xet'); Note = 'Only speeds up later downloads.' }
    @{ Name = 'PyTorch models'; Category = 'Editors and AI'; Level = 'Reinstall'; Env = 'TORCH_HOME'; Path = '%USERPROFILE%\.cache\torch'; Sub = @('hub'); Note = 'Downloaded again the next time code asks for it.' }
    @{ Name = 'Whisper models'; Category = 'Editors and AI'; Level = 'Reinstall'; Path = '%USERPROFILE%\.cache\whisper'; Note = 'Downloaded again the next time Whisper runs.' }
    @{ Name = 'Ollama models (all)'; Category = 'Editors and AI'; Level = 'Check first'; Env = 'OLLAMA_MODELS'; Path = '%USERPROFILE%\.ollama\models'; Sub = @('blobs', 'manifests'); Note = 'Removes every model, also ones you built from a Modelfile. For one model, use "ollama rm <name>". Quit Ollama first.' }
    @{ Name = 'LM Studio'; Category = 'Editors and AI'; Level = 'Check first'; Path = '%USERPROFILE%\.lmstudio\models'; Sub = @('*\*'); Each = $true; Note = 'Download it again in LM Studio. Models you added yourself exist only here.' }
)
# ==============================================================================
# CleanEngine.ps1 - the scan and the cleanup itself
# Both script blocks run in a background runspace, so they must be self-contained.
# Everything they need comes in $Job: TypeCode, Progress and the values listed below.
# ==============================================================================

$CleanScanScript = {
    # $Job also has: Rules, ProjectFolders, MinAgeDays
    param([hashtable]$Job)
    $ErrorActionPreference = 'Stop'
    if (-not ('WinsoftClean1.Disk' -as [type])) { Add-Type -Language CSharp -TypeDefinition $Job.TypeCode }
    [Threading.Thread]::CurrentThread.Priority = 'BelowNormal'
    $progress = $Job.Progress
    if ($null -eq $progress) { $progress = $Job.Progress = New-Object WinsoftClean1.CleanProgress }
    $minBytes = 1MB
    $items  = New-Object System.Collections.Generic.List[object]
    $notes  = New-Object System.Collections.Generic.List[string]

    function New-Item2 {
        param([string]$Name, [string]$Detail, [string]$Category, [string]$Action, [string]$Argument, [string[]]$Paths,
              [string]$Level, [string]$Note, [long]$Size, [bool]$SizeKnown = $true, [datetime]$LastUsed = [datetime]::MinValue, [bool]$Suggested)
        $i = New-Object WinsoftClean1.CleanItem
        $i.Name = $Name; $i.Detail = $Detail; $i.Category = $Category; $i.Action = $Action; $i.Argument = $Argument; $i.Paths = $Paths
        $i.Level = $Level; $i.Note = $Note; $i.SizeKnown = $SizeKnown; $i.Size = $Size; $i.LastUsed = $LastUsed
        $i.Suggested = $Suggested; $i.IsSelected = $Suggested
        $items.Add($i)
    }

    # --- 1. Caches from the rules
    foreach ($rule in $Job.Rules) {
        if ($progress.Cancel) { break }
        $progress.Text = $rule.Name
        try {
            $base = [Environment]::ExpandEnvironmentVariables($rule.Path)
            $envValue = if ($rule.Env) { [Environment]::GetEnvironmentVariable($rule.Env) } else { $null }
            if ($envValue) {
                # GOPATH may list several folders; Go downloads into the first one
                $base = ($envValue -split ';')[0].Trim('"')
                if ($rule.EnvSub) { $base = Join-Path $base $rule.EnvSub }
            }
            if (-not [IO.Path]::IsPathRooted($base) -or -not [WinsoftClean1.Disk]::IsDirectory($base)) { continue }
            $escaped = [Management.Automation.WildcardPattern]::Escape($base)
            if ($envValue -and $rule.Proof -and -not @($rule.Proof | Where-Object { Test-Path -Path (Join-Path $escaped $_) }).Count) { continue }

            $paths = if ($rule.Sub) {
                @(foreach ($s in $rule.Sub) { Get-Item -Path (Join-Path $escaped $s) -Force -ErrorAction SilentlyContinue | Where-Object { $_.PSIsContainer } | ForEach-Object { $_.FullName } })
            } else { @($base) }
            if ($paths.Count -eq 0) { continue }

            # A list, because the output of an "if" or "foreach" would unroll arrays of one path
            $sets = New-Object System.Collections.Generic.List[string[]]
            if ($rule.Each) { foreach ($p in $paths) { $sets.Add([string[]]@($p)) } } else { $sets.Add([string[]]$paths) }
            foreach ($set in $sets) {
                $bytes = [long]0; $newest = [datetime]::MinValue
                foreach ($p in $set) {
                    $info = [WinsoftClean1.Disk]::Measure($p, $progress)
                    $bytes += $info.Bytes
                    if ($info.Newest -gt $newest) { $newest = $info.Newest }
                }
                if ($bytes -lt $minBytes) { continue }
                $name = $rule.Name
                if ($rule.Each) {
                    $leaf = $set[0].Substring($base.TrimEnd('\').Length + 1) -replace '^hub\\(models|datasets|spaces)--', '' -replace '--', '/' -replace '\\', '/'
                    $name = "$name`: $leaf"
                }
                # One row per folder is removed whole; otherwise the folders stay and only get emptied
                New-Item2 -Name $name -Detail $(if ($rule.Each) { $set[0] } else { $base }) -Category $rule.Category `
                    -Action $(if ($rule.Each) { 'folder' } else { 'contents' }) -Paths $set -Level $rule.Level -Note $rule.Note `
                    -Size $bytes -LastUsed $newest -Suggested ($rule.Level -eq 'Automatic')
            }
        }
        catch { $notes.Add("$($rule.Name): $($_.Exception.Message)") }
    }

    # pnpm: projects can link into the store, so only pnpm itself may clean it
    try {
        $pnpm = Get-Command pnpm.exe, pnpm.cmd -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($pnpm -and -not $progress.Cancel) {
            $progress.Text = 'pnpm store'
            $r = [WinsoftClean1.Tool]::Run('cmd.exe', [string[]]@('/d', '/c', $pnpm.Name, 'store', 'path'), 20000)
            $store = ($r.Out -split "`n" | Where-Object { $_.Trim() } | Select-Object -Last 1)
            if ($r.Code -eq 0 -and $store -and [WinsoftClean1.Disk]::IsDirectory($store.Trim())) {
                $info = [WinsoftClean1.Disk]::Measure($store.Trim(), $progress)
                if ($info.Bytes -ge $minBytes) {
                    New-Item2 -Name 'pnpm store (unused packages)' -Detail $store.Trim() -Category 'Package caches' -Action 'pnpm' -Argument $pnpm.Name -Level 'Automatic' `
                        -Note 'Runs "pnpm store prune", which removes only packages that no project uses.' -Size $info.Bytes -SizeKnown $false -LastUsed $info.Newest -Suggested $true
                }
            }
        }
    } catch { $notes.Add("pnpm: $($_.Exception.Message)") }

    # --- 2. Projects
    $git = Get-Command git.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    $walker = New-Object WinsoftClean1.ProjectWalker
    $seenRoots = @()
    foreach ($root in @($Job.ProjectFolders | Where-Object { $_ } | Sort-Object Length)) {
        if ($progress.Cancel) { break }
        $r = $root.TrimEnd('\') + '\'
        # A folder inside another chosen folder is already covered
        if (@($seenRoots | Where-Object { $r.StartsWith($_, [StringComparison]::OrdinalIgnoreCase) }).Count) { continue }
        $seenRoots += $r
        if ([WinsoftClean1.Disk]::IsDirectory($root)) { $walker.Walk($root, $progress) }
        else { $notes.Add("Project folder not found: $root") }
    }

    foreach ($group in @($walker.Found | Group-Object -Property Project, Kind)) {
        if ($progress.Cancel) { break }
        $first = $group.Group[0]
        $project = $first.Project
        $progress.Text = $project
        $found = @($group.Group)
        $verified = $true
        try {
            if ($first.InGit) {
                if (-not $git) { $verified = $false }
                else {
                    # Drop every folder that holds files tracked by Git, and (for dist, bin...) every
                    # folder that Git does not ignore. Ask in batches to keep the command line short.
                    $keepList = @()
                    for ($i = 0; $i -lt $found.Count; $i += 40) {
                        $batch = @($found[$i..([Math]::Min($i + 39, $found.Count - 1))])
                        $rel = [string[]]@($batch | ForEach-Object { $_.Path.Substring($project.TrimEnd('\').Length + 1).Replace('\', '/') })
                        $gitArgs = @('-C', $project, '-c', 'core.fsmonitor=false', '-c', 'core.quotepath=false')
                        $tracked = [WinsoftClean1.Tool]::Run($git.Source, [string[]]($gitArgs + @('--literal-pathspecs', 'ls-files', '--') + $rel), 60000)
                        if ($tracked.Code -ne 0) { $verified = $false; $keepList += $batch; continue }
                        $trackedLines = @($tracked.Out -split "`n" | Where-Object { $_ })
                        $ignored = @()
                        if ($first.NeedsGit) {
                            # check-ignore takes plain paths and refuses --literal-pathspecs
                            $ig = [WinsoftClean1.Tool]::Run($git.Source, [string[]]($gitArgs + @('check-ignore', '--') + $rel), 60000)
                            if ($ig.Code -gt 1) { $verified = $false }
                            $ignored = @($ig.Out -split "`n" | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('/') })
                        }
                        for ($j = 0; $j -lt $batch.Count; $j++) {
                            $prefix = $rel[$j] + '/'
                            $isTracked = $false
                            foreach ($t in $trackedLines) { if ($t.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { $isTracked = $true; break } }
                            if ($isTracked) { continue }
                            if ($first.NeedsGit -and $ignored -notcontains $rel[$j]) { continue }
                            $keepList += $batch[$j]
                        }
                    }
                    $found = @($keepList)
                }
                # Without an answer from Git, generated and hand-made folders look the same
                if ($first.NeedsGit -and -not $verified) { continue }
            }
            if ($found.Count -eq 0) { continue }

            $bytes = [long]0
            foreach ($a in $found) { $bytes += [WinsoftClean1.Disk]::Measure($a.Path, $progress).Bytes }
            if ($bytes -lt $minBytes) { continue }
            $last = [datetime]::MinValue
            if ($walker.Newest.ContainsKey($project)) { $last = $walker.Newest[$project] }

            $level = 'Automatic'; $note = 'Made again the next time you build or run the project.'
            switch ($first.Kind) {
                'node_modules' { $level = 'Reinstall'; $note = 'Run "npm install" (or pnpm, yarn, bun) in the project before you use it again.' }
                'Python environment' {
                    $level = 'Reinstall'; $note = 'Create it again with "uv sync" or "pip install" before you use the project. Scheduled scripts that use this environment stop working until then.'
                    if (@($found | Where-Object { -not $_.HasManifest }).Count) { $level = 'Check first'; $note = 'No requirements file or pyproject.toml next to it, so the list of installed packages exists only here.' }
                }
                'Build output' { $level = 'Check first'; $note = 'Git ignores it, so it looks generated. Make sure nothing in it was made by hand or is being served.' }
                '.NET build (bin, obj)' { $level = 'Check first'; $note = 'Git ignores it. Make sure no program is run from the bin folder.' }
                'Unfinished cleanup' { $note = 'Left by an earlier cleanup that was interrupted.' }
            }
            if (-not $verified) { $level = 'Check first'; $note += ' Git could not confirm that no tracked file is inside.' }
            $old = ($last -eq [datetime]::MinValue) -or (([datetime]::UtcNow - $last).TotalDays -ge $Job.MinAgeDays)
            $detail = if ($found.Count -eq 1) { $found[0].Path } else { "$($found.Count) folders in $project" }
            New-Item2 -Name ("{0}: {1}" -f (Split-Path -Leaf $project), $first.Kind) -Detail $detail -Category 'Projects' -Action 'folder' `
                -Paths ([string[]]@($found | ForEach-Object { $_.Path })) -Level $level -Note $note -Size $bytes -LastUsed $last -Suggested ($level -eq 'Automatic' -and $old)
        }
        catch { $notes.Add("$project`: $($_.Exception.Message)") }
    }

    # --- 3. Docker. Volumes are never listed: they hold data such as databases.
    function ConvertFrom-DockerSize {
        param([string]$Text)
        if ($Text -notmatch '^\s*([\d.]+)\s*([kKMGT]?)B') { return [long]0 }
        $unit = @{ '' = 1; 'k' = 1e3; 'M' = 1e6; 'G' = 1e9; 'T' = 1e12 }
        return [long]([double]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture) * $unit[$Matches[2]])
    }
    try {
        $docker = Get-Command docker.exe -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($docker -and -not $progress.Cancel) {
            $progress.Text = 'Docker'
            # Only the engine on this PC: a context can also point at a server
            $dockerHost = $env:DOCKER_HOST
            if (-not $dockerHost) {
                $ctx = [WinsoftClean1.Tool]::Run($docker.Source, [string[]]@('context', 'inspect', '--format', '{{.Endpoints.docker.Host}}'), 15000)
                $dockerHost = $ctx.Out.Trim()
            }
            if ($dockerHost -notlike 'npipe:*') { if ($dockerHost) { $notes.Add("Docker was skipped: it is connected to $dockerHost, not to this PC.") } }
            else {
                $df = [WinsoftClean1.Tool]::Run($docker.Source, [string[]]@('-H', $dockerHost, 'system', 'df', '--format', '{{.Type}}|{{.Reclaimable}}'), 60000)
                if ($df.Code -ne 0) { $notes.Add('Docker is installed but not running. Start Docker Desktop and scan again to include images and build cache.') }
                else {
                    $free = @{}
                    foreach ($l in ($df.Out -split "`n")) { $p = $l -split '\|'; if ($p.Count -eq 2) { $free[$p[0]] = ConvertFrom-DockerSize $p[1] } }
                    $rows = @(
                        @('Build Cache', 'Docker build cache', 'builder prune', 'Automatic', 'The next image build is slower.'),
                        @('Images', 'Docker images without a container', 'image prune', 'Reinstall', 'Images that no container uses. Pull or build them again when needed; images you built yourself and never pushed are lost.'),
                        @('Containers', 'Stopped Docker containers', 'container prune', 'Check first', 'Files written inside a stopped container are lost. Volumes are kept.')
                    )
                    foreach ($row in $rows) {
                        if ($free[$row[0]] -lt $minBytes) { continue }
                        New-Item2 -Name $row[1] -Detail "docker $($row[2])" -Category 'Docker and WSL' -Action 'docker' -Argument "$dockerHost|$($row[2])" `
                            -Level $row[3] -Note $row[4] -Size $free[$row[0]] -Suggested ($row[3] -eq 'Automatic')
                    }
                }
            }
        }
    } catch { $notes.Add("Docker: $($_.Exception.Message)") }

    # --- 4. Virtual disks of WSL and Docker: they grow, but never shrink by themselves
    try {
        $disks = New-Object System.Collections.Generic.List[object]
        foreach ($key in @(Get-ChildItem 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss' -ErrorAction SilentlyContinue)) {
            $v = Get-ItemProperty -LiteralPath $key.PSPath
            if (-not $v.DistributionName -or -not $v.BasePath -or $v.DistributionName -like 'docker-desktop*') { continue }
            $file = if ($v.PSObject.Properties['VhdFileName'] -and $v.VhdFileName) { $v.VhdFileName } else { 'ext4.vhdx' }
            $disks.Add(@("WSL disk: $($v.DistributionName)", (Join-Path ($v.BasePath -replace '^\\\\\?\\', '') $file), $v.DistributionName))
        }
        $dockerRoots = @((Join-Path $env:LOCALAPPDATA 'Docker\wsl'))
        $store = Join-Path $env:APPDATA 'Docker\settings-store.json'
        if (Test-Path -LiteralPath $store) {
            $custom = (Get-Content -LiteralPath $store -Raw -Encoding UTF8 | ConvertFrom-Json).PSObject.Properties['CustomWslDistroDir']
            if ($custom -and $custom.Value) { $dockerRoots += [string]$custom.Value }
        }
        foreach ($d in $dockerRoots) {
            foreach ($f in @('disk\docker_data.vhdx', 'data\ext4.vhdx')) { $disks.Add(@('Docker Desktop disk', (Join-Path $d $f), '')) }
        }
        foreach ($d in $disks) {
            if (-not [IO.File]::Exists($d[1])) { continue }
            $size = ([IO.FileInfo]$d[1]).Length
            if ($size -lt 1GB) { continue }
            if ($d[1] -notmatch '^[\x20-\x7E]+$') { $notes.Add("$($d[0]) cannot be compacted here: its path has characters diskpart may not read ($($d[1]))."); continue }
            New-Item2 -Name $d[0] -Detail $d[1] -Category 'Docker and WSL' -Action 'vhdx' -Argument $d[2] -Paths @($d[1]) -Level 'Check first' `
                -Note 'Gives space that Linux no longer uses back to Windows. No files are deleted. Stops WSL and everything running in it, needs an admin prompt, and can take several minutes. Clean inside Linux or Docker first.' `
                -Size $size -SizeKnown $false
        }
    } catch { $notes.Add("WSL: $($_.Exception.Message)") }

    return [PSCustomObject]@{ Items = $items.ToArray(); Notes = $notes.ToArray(); Cancelled = $progress.Cancel }
}

# Runs elevated. diskpart is the only built-in tool that compacts a virtual disk on every edition.
$CompactWorkerCode = @'
param([string]$ListPath)
$host.UI.RawUI.WindowTitle = 'Compact virtual disks - Winsoft'
$parsed = Get-Content -LiteralPath $ListPath -Raw -Encoding UTF8 | ConvertFrom-Json
foreach ($vhd in @($parsed)) {
    if ($vhd -notmatch '^[A-Za-z]:\\[^"<>|?*]+\.vhdx$' -or -not (Test-Path -LiteralPath $vhd)) { continue }
    Write-Host ('Compacting {0} ...' -f $vhd) -ForegroundColor Yellow
    $s = Join-Path $env:TEMP ('winsoft_diskpart_{0}.txt' -f [guid]::NewGuid().ToString('N'))
    try {
        Set-Content -LiteralPath $s -Encoding Ascii -Value @("select vdisk file=`"$vhd`"", 'attach vdisk readonly', 'compact vdisk', 'detach vdisk')
        & "$env:SystemRoot\System32\diskpart.exe" /s $s | Out-Host
        if ($LASTEXITCODE -ne 0) {
            # The script stops at the first error, so make sure the disk is not left attached
            Set-Content -LiteralPath $s -Encoding Ascii -Value @("select vdisk file=`"$vhd`"", 'detach vdisk noerr')
            & "$env:SystemRoot\System32\diskpart.exe" /s $s | Out-Null
        }
    }
    finally { Remove-Item -LiteralPath $s -Force -ErrorAction SilentlyContinue }
}
'@

$CleanRunScript = {
    # $Job also has: Items, DeleteMode, Hwnd, Keep, System, CompactWorker
    param([hashtable]$Job)
    $ErrorActionPreference = 'Stop'
    $progress = $Job.Progress
    $report = New-Object System.Collections.Generic.List[object]
    $total = [long]0

    function Add-Report {
        param($Item, [string]$Text, [long]$Bytes, [bool]$Ok)
        $report.Add([PSCustomObject]@{ Item = $Item; Text = $Text; Bytes = $Bytes; Ok = $Ok })
    }

    foreach ($item in @($Job.Items | Where-Object { $_.Action -ne 'vhdx' })) {
        if ($progress.Cancel) { break }
        $progress.Text = $item.Name
        try {
            if ($item.Action -eq 'docker' -or $item.Action -eq 'pnpm') {
                if ($item.Action -eq 'docker') {
                    $dockerHost, $verb = $item.Argument -split '\|'
                    $toolArgs = @('-H', $dockerHost) + ($verb -split ' ') + @('--force')
                    if ($verb -ne 'container prune') { $toolArgs += '--all' }
                    $r = [WinsoftClean1.Tool]::Run((Get-Command docker.exe).Source, [string[]]$toolArgs, 1800000)
                }
                else { $r = [WinsoftClean1.Tool]::Run('cmd.exe', [string[]]@('/d', '/c', $item.Argument, 'store', 'prune'), 1800000) }
                if ($r.Code -eq 0) {
                    $freed = if ($item.SizeKnown) { $item.Size } else { [long]0 }
                    $total += $freed
                    Add-Report $item 'Cleaned' $freed $true
                }
                else { Add-Report $item $(if ($r.TimedOut) { 'Stopped after 30 minutes' } else { "Failed (exit $($r.Code))" }) 0 $false }
                continue
            }

            $recycle = ($Job.DeleteMode -eq 'recycle') -or ($Job.DeleteMode -eq 'smart' -and $item.Category -eq 'Projects')
            $bytes = [long]0; $failed = 0; $why = $null
            foreach ($path in $item.Paths) {
                if ($progress.Cancel) { break }
                if (-not [WinsoftClean1.Disk]::Exists($path)) { continue }
                # Checked again here, right before deleting: the scan may be old by now
                $unsafe = [WinsoftClean1.Disk]::WhyUnsafe($path, [string[]]$Job.Keep, [string[]]$Job.System)
                if ($unsafe) { $failed++; if (-not $why) { $why = $unsafe }; continue }
                $r = if ($item.Action -eq 'contents') { [WinsoftClean1.Disk]::ClearFolder($path, $recycle, $Job.Hwnd, $progress) }
                     elseif ($recycle) { [WinsoftClean1.Disk]::RecycleFolder($path, $Job.Hwnd, $progress) }
                     else { [WinsoftClean1.Disk]::DeleteFolder($path) }
                $bytes += $r.Bytes; $failed += $r.Failed
                if (-not $why) { $why = $r.Error }
            }
            $total += $bytes
            $done = if ($recycle) { 'In Recycle Bin' } else { 'Cleaned' }
            if ($failed -eq 0) { Add-Report $item $(if ($progress.Cancel) { 'Stopped' } else { $done }) $bytes $true }
            elseif ($bytes -gt 0) { Add-Report $item "Partly cleaned, $failed skipped. $why" $bytes $false }
            else { Add-Report $item "Not cleaned. $why" 0 $false }
        }
        catch { Add-Report $item "Failed: $($_.Exception.Message)" 0 $false }
    }

    # Virtual disks last, so space freed inside them above can be given back too
    $vhds = @($Job.Items | Where-Object { $_.Action -eq 'vhdx' })
    if ($vhds.Count -gt 0 -and -not $progress.Cancel) {
        $listFile = $null; $workerFile = $null
        try {
            $wsl = Join-Path $env:SystemRoot 'System32\wsl.exe'
            foreach ($v in $vhds) {
                if (-not $v.Argument) { continue }
                # Tell the disk which blocks are free; without this, compacting finds little
                $progress.Text = "$($v.Name): marking free space"
                $null = [WinsoftClean1.Tool]::Run($wsl, [string[]]@('-d', $v.Argument, '-u', 'root', '--', 'fstrim', '-a'), 300000)
            }
            $progress.Text = 'Stopping WSL'
            $null = [WinsoftClean1.Tool]::Run($wsl, [string[]]@('--shutdown'), 60000)
            Start-Sleep -Seconds 8     # WSL lets go of its disks a few seconds after the shutdown
            $id = [guid]::NewGuid().ToString('N')
            $listFile = Join-Path $env:TEMP "winsoft_vhd_$id.json"
            $workerFile = Join-Path $env:TEMP "winsoft_vhd_$id.ps1"
            ConvertTo-Json -InputObject @($vhds | ForEach-Object { $_.Paths[0] }) | Set-Content -LiteralPath $listFile -Encoding UTF8
            Set-Content -LiteralPath $workerFile -Value $Job.CompactWorker -Encoding UTF8
            $before = @{}
            foreach ($v in $vhds) { $before[$v.Paths[0]] = ([IO.FileInfo]$v.Paths[0]).Length }
            $progress.Text = 'Compacting virtual disks (see the administrator window)'
            Start-Process powershell.exe -Verb RunAs -Wait -ErrorAction Stop -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$workerFile`"", '-ListPath', "`"$listFile`"")
            foreach ($v in $vhds) {
                $freed = $before[$v.Paths[0]] - ([IO.FileInfo]$v.Paths[0]).Length
                if ($freed -gt 0) { $total += $freed; Add-Report $v 'Compacted' $freed $true }
                else { Add-Report $v 'No space to give back, or the disk was in use' 0 $false }
            }
        }
        catch { foreach ($v in $vhds) { Add-Report $v "Not compacted: $($_.Exception.Message)" 0 $false } }
        finally { foreach ($f in @($listFile, $workerFile)) { if ($f) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue } } }
    }
    return [PSCustomObject]@{ Report = $report.ToArray(); Bytes = $total; Cancelled = $progress.Cancel }
}
# ==============================================================================
# GroupPolicy.ps1 - back up and restore Local Group Policy with Microsoft's LGPO.exe
# Backups use the same layout as LGPO-Tool.bat: GPO_yyyyMMdd_HHmmss\{GUID}\ plus info.txt,
# so the two tools can read each other's folders.
# ==============================================================================

$LgpoDownloadUrl  = 'https://download.microsoft.com/download/8/5/C/85C25433-A1B0-4FFA-9429-7E023E7DA8D8/LGPO.zip'
$LgpoDownloadPage = 'https://www.microsoft.com/en-us/download/details.aspx?id=55319'
$LgpoDefaultPath  = Join-Path $env:LOCALAPPDATA 'Winsoft\LGPO\LGPO.exe'

$LgpoWingetId     = 'Microsoft.SecurityComplianceToolkit.LGPO'

function Find-WingetLgpo {
    # LGPO.exe files installed by winget, for this user or for all users. The file itself is
    # used and not the "lgpo" link, because this window's PATH may be older than the install.
    # Also runs in the background job, so it must not use anything else from this script.
    [OutputType([string[]])]
    param([string]$PackageId)
    foreach ($base in @((Join-Path $env:LOCALAPPDATA 'Microsoft'), $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramW6432 | Where-Object { $_ } | Select-Object -Unique)) {
        $packages = Join-Path $base 'WinGet\Packages'
        if (-not (Test-Path -LiteralPath $packages)) { continue }
        Get-ChildItem -LiteralPath $packages -Directory -Filter "${PackageId}_*" -ErrorAction SilentlyContinue |
            ForEach-Object { Get-ChildItem -LiteralPath $_.FullName -Recurse -File -Filter 'LGPO.exe' -ErrorAction SilentlyContinue } |
            ForEach-Object { $_.FullName }
    }
    # A custom package folder in the winget settings is only found through the link
    $link = Get-Command lgpo.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($link) { $link.Source }
}

function Test-LgpoFile {
    # True only for a file with a valid Microsoft signature, because it is run as administrator
    [OutputType([bool])]
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    $sig = Get-AuthenticodeSignature -LiteralPath $Path
    return ($sig.Status -eq 'Valid' -and $sig.SignerCertificate.Subject -match '(^|, )O=Microsoft Corporation(,|$)')
}

function Get-PolicyBackups {
    <#
    .SYNOPSIS
    List the policy backups in a folder, newest first.

    .OUTPUTS
    Objects with Name, Folder, GpoFolder, Date, DateText, Description, Computer, Contents and IsComplete.
    #>
    param([string]$Folder)
    if ([string]::IsNullOrWhiteSpace($Folder) -or -not (Test-Path -LiteralPath $Folder -PathType Container)) { return }
    foreach ($dir in @(Get-ChildItem -LiteralPath $Folder -Directory -Filter 'GPO_*' -ErrorAction SilentlyContinue | Sort-Object Name -Descending)) {
        $date = [datetime]::MinValue
        if (-not [datetime]::TryParseExact($dir.Name.Substring(4), 'yyyyMMdd_HHmmss', [Globalization.CultureInfo]::InvariantCulture, 'None', [ref]$date)) { $date = $dir.CreationTime }
        $gpo = Get-ChildItem -LiteralPath $dir.FullName -Directory -Filter '{*}' -ErrorAction SilentlyContinue | Select-Object -First 1

        $description = ''; $computer = ''
        $infoFile = Join-Path $dir.FullName 'info.txt'
        if (Test-Path -LiteralPath $infoFile) {
            $info = @(Get-Content -LiteralPath $infoFile -Encoding UTF8 -ErrorAction SilentlyContinue)
            if ($info.Count -gt 0) { $description = [string]$info[0] }
            $line = $info | Where-Object { $_ -match '^Computer\s*:\s*(.+)$' } | Select-Object -First 1
            if ($line) { $computer = ($line -replace '^Computer\s*:\s*', '').Trim() }
        }
        $parts = New-Object System.Collections.Generic.List[string]
        if ($gpo) {
            $sys = Join-Path $gpo.FullName 'DomainSysvol\GPO'
            if (Test-Path -LiteralPath (Join-Path $sys 'Machine\registry.pol')) { $parts.Add('Computer') }
            if (Test-Path -LiteralPath (Join-Path $sys 'User\registry.pol')) { $parts.Add('User') }
            if (Test-Path -LiteralPath (Join-Path $sys 'Machine\microsoft\windows nt\SecEdit\GptTmpl.inf')) { $parts.Add('Security') }
            if (Test-Path -LiteralPath (Join-Path $sys 'Machine\microsoft\windows nt\Audit\audit.csv')) { $parts.Add('Audit') }
        }
        [PSCustomObject]@{
            Name        = $dir.Name
            Folder      = $dir.FullName
            GpoFolder   = $(if ($gpo) { $gpo.FullName } else { '' })
            Date        = $date
            DateText    = $date.ToString('yyyy-MM-dd HH:mm')
            Description = $description
            Computer    = $computer
            Contents    = $(if (-not $gpo) { 'Incomplete' } elseif ($parts.Count) { $parts -join ', ' } else { 'No settings' })
            IsComplete  = [bool]$gpo
        }
    }
}

# Runs elevated. All values come from a JSON file, so nothing is pasted into code.
# Job: Action (backup, restore), Lgpo, Folder, Description, GpoFolder, Exact, ResultPath
$PolicyWorkerCode = @'
param([string]$JobPath)
$ErrorActionPreference = 'Stop'
$host.UI.RawUI.WindowTitle = 'Local Group Policy - Winsoft'
$job = Get-Content -LiteralPath $JobPath -Raw -Encoding UTF8 | ConvertFrom-Json
$utf8 = New-Object System.Text.UTF8Encoding $false

function Invoke-Lgpo {
    # Run LGPO.exe, show and log its output, return the exit code
    param([string[]]$LgpoArgs, [string]$Log)
    $ErrorActionPreference = 'Continue'    # LGPO writes its banner to stderr
    $global:LASTEXITCODE = -1
    $out = @(& $job.Lgpo @LgpoArgs 2>&1 | ForEach-Object { Write-Host "    $_"; "$_" })
    $code = $LASTEXITCODE
    if ($Log) { [IO.File]::AppendAllText($Log, ($out -join "`r`n") + "`r`n", $utf8) }
    return $code
}

function Backup-Policy {
    param([string]$Description)
    $name = 'GPO_' + (Get-Date -Format 'yyyyMMdd_HHmmss')
    $dest = Join-Path $job.Folder $name
    if (Test-Path -LiteralPath $dest) { throw "The folder $dest already exists." }
    $null = New-Item -ItemType Directory -Path $dest -Force
    $clean = ($Description -replace '["\r\n]', ' ').Trim().TrimEnd('\')
    if (-not $clean) { $clean = "Backup $name" }
    Write-Host "Backing up to $dest" -ForegroundColor Yellow
    $code = Invoke-Lgpo -LgpoArgs @('/b', $dest, '/n', $clean) -Log (Join-Path $dest 'lgpo_backup.log')
    if ($code -ne 0) { throw "LGPO backup failed with exit code $code. See lgpo_backup.log in $dest" }
    if (-not (Get-ChildItem -LiteralPath $dest -Directory -Filter '{*}')) { throw "LGPO made no backup folder in $dest" }
    $info = @($clean, "Computer : $env:COMPUTERNAME", "User     : $env:USERDOMAIN\$env:USERNAME", "Date     : $($name.Substring(4))", [Environment]::OSVersion.VersionString)
    [IO.File]::WriteAllText((Join-Path $dest 'info.txt'), ($info -join "`r`n") + "`r`n", $utf8)
    return $dest
}

$result = @{ Ok = $false; Message = ''; Backup = '' }
try {
    $sig = Get-AuthenticodeSignature -LiteralPath $job.Lgpo
    if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch '(^|, )O=Microsoft Corporation(,|$)') { throw 'LGPO.exe has no valid Microsoft signature.' }

    if ($job.Action -eq 'backup') {
        $result.Backup = Backup-Policy -Description $job.Description
        $result.Message = 'Backup saved.'
    }
    else {
        if (-not (Test-Path -LiteralPath $job.GpoFolder -PathType Container)) { throw "Backup not found: $($job.GpoFolder)" }
        # Always keep a way back. If this backup fails, nothing is changed.
        $result.Backup = Backup-Policy -Description ('Before restoring ' + $job.Description)

        # LGPO only adds and overwrites. To get back to the state of the backup, the current
        # Administrative Templates settings have to be moved out of the way first.
        $moved = @()
        try {
            if ($job.Exact) {
                foreach ($side in 'Machine', 'User') {
                    $pol = Join-Path $env:SystemRoot "System32\GroupPolicy\$side\registry.pol"
                    if (Test-Path -LiteralPath $pol) {
                        $aside = Join-Path $result.Backup "replaced_$side.pol"
                        Move-Item -LiteralPath $pol -Destination $aside
                        $moved += , @($pol, $aside)
                    }
                }
            }
            Write-Host "Restoring $($job.GpoFolder)" -ForegroundColor Yellow
            $code = Invoke-Lgpo -LgpoArgs @('/g', $job.GpoFolder) -Log (Join-Path $result.Backup 'lgpo_restore.log')
            if ($code -ne 0) { throw "LGPO restore failed with exit code $code." }
        }
        catch {
            foreach ($m in $moved) { Copy-Item -LiteralPath $m[1] -Destination $m[0] -Force }
            throw
        }
        Write-Host 'Refreshing policy' -ForegroundColor Yellow
        $ErrorActionPreference = 'Continue'
        $global:LASTEXITCODE = 0
        & "$env:SystemRoot\System32\gpupdate.exe" /force | Out-Host
        $result.Message = if ($LASTEXITCODE -eq 0) { 'Policy restored.' } else { "Policy restored, but gpupdate ended with code $LASTEXITCODE." }
    }
    $result.Ok = $true
}
catch { $result.Message = $_.Exception.Message; Write-Host $_.Exception.Message -ForegroundColor Red }
[IO.File]::WriteAllText($job.ResultPath, (ConvertTo-Json -InputObject $result), $utf8)
'@

$LgpoSetupScript = {
    # $Job: Winget (path or empty), PackageId, Finder (text of Find-WingetLgpo), Url, Target.
    # Returns 'winget' or 'download'; throws when neither way gives a file signed by Microsoft.
    param([hashtable]$Job)
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'

    function Test-Signed {
        param([string]$Path)
        $sig = Get-AuthenticodeSignature -LiteralPath $Path
        return ($sig.Status -eq 'Valid' -and $sig.SignerCertificate.Subject -match '(^|, )O=Microsoft Corporation(,|$)')
    }

    if ($Job.Winget) {
        try {
            $ErrorActionPreference = 'Continue'    # winget text on stderr must not count as an error
            & $Job.Winget install --id $Job.PackageId --exact --source winget --silent --disable-interactivity --accept-package-agreements --accept-source-agreements 2>&1 | Out-Null
        } catch { }
        finally { $ErrorActionPreference = 'Stop' }
        # Look for the file instead of the exit code: "already installed" is not a failure here
        foreach ($file in @(& ([scriptblock]::Create($Job.Finder)) -PackageId $Job.PackageId)) { if (Test-Signed $file) { return 'winget' } }
    }

    $temp = Join-Path $env:TEMP ('winsoft_lgpo_' + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $temp
    try {
        $zip = Join-Path $temp 'LGPO.zip'
        Invoke-WebRequest -Uri $Job.Url -OutFile $zip -UseBasicParsing
        Expand-Archive -LiteralPath $zip -DestinationPath $temp -Force
        $exe = Get-ChildItem -LiteralPath $temp -Recurse -Filter 'LGPO.exe' | Select-Object -First 1
        if (-not $exe) { throw 'LGPO.exe is not in the downloaded file.' }
        if (-not (Test-Signed $exe.FullName)) { throw 'The downloaded LGPO.exe has no valid Microsoft signature.' }
        $dir = Split-Path -Parent $Job.Target
        if (-not (Test-Path -LiteralPath $dir)) { $null = New-Item -ItemType Directory -Path $dir -Force }
        Copy-Item -LiteralPath $exe.FullName -Destination $Job.Target -Force
    }
    finally { Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue }
    return 'download'
}
# ==============================================================================
# PcSpecs.ps1 - read the specs of this PC (hardware, Windows, network)
# Only reads, needs no admin rights and sends nothing anywhere.
# ==============================================================================

$SpecScanScript = {
    # Runs in a background runspace, so it must be self-contained. Returns a list of sections:
    #   Title, Column (0 left, 1 right) and Rows: Label, Value, Percent (-1 = no bar), IsPrivate
    # IsPrivate marks what should not end up in a forum post: serial number, IP and MAC addresses.
    param([hashtable]$Job)
    $ErrorActionPreference = 'Stop'
    $sections = New-Object System.Collections.Generic.List[object]
    $script:rows = $null
    $inv = [Globalization.CultureInfo]::InvariantCulture

    function Add-Row {
        param([string]$Label, $Value, [double]$Percent = -1, [switch]$Private)
        $text = ([string]$Value).Trim()
        if (-not $text) { return }
        $script:rows.Add([PSCustomObject]@{ Label = $Label; Value = $text; Percent = $Percent; HasBar = ($Percent -ge 0); IsPrivate = [bool]$Private })
    }
    function Add-Section {
        # One part that cannot be read must not hide the others
        param([string]$Title, [int]$Column, [scriptblock]$Read)
        $script:rows = New-Object System.Collections.Generic.List[object]
        try { . $Read } catch { Add-Row 'Not complete' "Windows did not give all details: $($_.Exception.Message)" }
        if ($script:rows.Count) { $sections.Add([PSCustomObject]@{ Title = $Title; Column = $Column; Rows = $script:rows.ToArray() }) }
    }
    function Get-Cim {
        param([string]$Class, [string]$Namespace = 'root/cimv2', [string]$Filter)
        $cimArgs = @{ ClassName = $Class; Namespace = $Namespace; OperationTimeoutSec = 20 }
        if ($Filter) { $cimArgs.Filter = $Filter }
        return @(Get-CimInstance @cimArgs)
    }
    function Get-RegValue {
        param([string]$Path, [string]$Name)
        $key = Get-ItemProperty -LiteralPath $Path -ErrorAction SilentlyContinue
        if ($key -and $key.PSObject.Properties[$Name]) { return $key.$Name }
    }
    function Format-Size {
        param([double]$Bytes)
        foreach ($u in @(@(1TB, 'TB', '0.##'), @(1GB, 'GB', '0.#'), @(1MB, 'MB', '0'))) {
            if ($Bytes -ge $u[0]) { return ($Bytes / $u[0]).ToString($u[2], $inv) + ' ' + $u[1] }
        }
        return ($Bytes / 1KB).ToString('0', $inv) + ' KB'
    }
    function Get-RealText {
        # Many boards ship with the maker's template text still in place
        param($Text)
        $t = ([string]$Text).Trim()
        if ($t -match '^(To Be Filled By O\.?E\.?M\.?|Default string|System (manufacturer|Product Name|Serial Number|Version)|Not Specified|Not Applicable|None|Unknown|O\.E\.M\.|INVALID|0+)$') { return '' }
        return $t
    }

    Add-Section 'Computer' 0 {
        $cs = Get-Cim Win32_ComputerSystem | Select-Object -First 1
        Add-Row 'Name' $env:COMPUTERNAME
        Add-Row 'Model' ((@((Get-RealText $cs.Manufacturer), (Get-RealText $cs.Model)) | Where-Object { $_ }) -join ' ')
        $kind = @{ 1 = 'Desktop'; 2 = 'Laptop or tablet'; 3 = 'Workstation'; 4 = 'Server'; 5 = 'Small office server'; 7 = 'Server' }[[int]$cs.PCSystemType]
        Add-Row 'Type' $kind
        Add-Row $(if ($cs.PartOfDomain) { 'Domain' } else { 'Workgroup' }) $cs.Domain
        $board = Get-Cim Win32_BaseBoard | Select-Object -First 1
        Add-Row 'Motherboard' ((@((Get-RealText $board.Manufacturer), (Get-RealText $board.Product)) | Where-Object { $_ }) -join ' ')
        $bios = Get-Cim Win32_BIOS | Select-Object -First 1
        $biosDate = if ($bios.ReleaseDate) { ' (' + ([datetime]$bios.ReleaseDate).ToString('yyyy-MM-dd') + ')' } else { '' }
        Add-Row 'BIOS' "$($bios.SMBIOSBIOSVersion)$biosDate"
        Add-Row 'Serial number' (Get-RealText $bios.SerialNumber) -Private
        foreach ($b in (Get-Cim Win32_Battery)) { Add-Row 'Battery' "$($b.EstimatedChargeRemaining)% charged" ([Math]::Min(100, [double]$b.EstimatedChargeRemaining)) }
    }

    Add-Section 'Windows' 0 {
        $os = Get-Cim Win32_OperatingSystem | Select-Object -First 1
        $cv = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
        Add-Row 'Edition' ($os.Caption -replace '^Microsoft\s+', '')
        Add-Row 'Version' (Get-RegValue $cv 'DisplayVersion')
        $ubr = Get-RegValue $cv 'UBR'
        Add-Row 'Build' $(if ($null -ne $ubr) { "$($os.BuildNumber).$ubr" } else { $os.BuildNumber })
        Add-Row 'Architecture' $os.OSArchitecture
        if ($os.InstallDate) { Add-Row 'Installed' ([datetime]$os.InstallDate).ToString('yyyy-MM-dd') }
        if ($os.LastBootUpTime) {
            $up = (Get-Date) - [datetime]$os.LastBootUpTime
            $upText = if ($up.TotalDays -ge 1) { "$([int][Math]::Floor($up.TotalDays)) d $($up.Hours) h" } else { "$($up.Hours) h $($up.Minutes) min" }
            Add-Row 'Running for' "$upText (since $(([datetime]$os.LastBootUpTime).ToString('yyyy-MM-dd HH:mm')))"
        }
        $secureBoot = Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\State' 'UEFISecureBootEnabled'
        Add-Row 'Secure Boot' $(if ($secureBoot -eq 1) { 'On' } elseif ($null -ne $secureBoot) { 'Off' } else { 'Not supported (legacy BIOS mode)' })
        # Win32_Tpm needs admin rights; the device list does not
        $tpm = Get-Cim Win32_PnPEntity -Filter "PNPClass = 'SecurityDevices'" | Where-Object { $_.Name -match 'Trusted Platform Module|TPM' } | Select-Object -First 1
        Add-Row 'TPM' $(if ($tpm) { $tpm.Name } else { 'Not found' })
    }

    Add-Section 'Processor' 0 {
        $cpus = Get-Cim Win32_Processor
        $hypervisor = [bool](Get-Cim Win32_ComputerSystem | Select-Object -First 1).HypervisorPresent
        foreach ($cpu in $cpus) {
            Add-Row 'Name' (($cpu.Name -replace '\((R|TM)\)', '') -replace '\s+', ' ')
            Add-Row 'Cores' "$($cpu.NumberOfCores) cores, $($cpu.NumberOfLogicalProcessors) threads"
            if ($cpu.MaxClockSpeed) { Add-Row 'Base speed' (([double]$cpu.MaxClockSpeed / 1000).ToString('0.0#', $inv) + ' GHz') }
            if ($cpu.L3CacheSize) { Add-Row 'L3 cache' (Format-Size ([double]$cpu.L3CacheSize * 1KB)) }
        }
        # With Hyper-V or WSL running, Windows reports the firmware flag as off
        Add-Row 'Virtualization' $(if ($hypervisor -or $cpus[0].VirtualizationFirmwareEnabled) { 'On' } else { 'Off' })
    }

    Add-Section 'Memory' 0 {
        $os = Get-Cim Win32_OperatingSystem | Select-Object -First 1
        $sticks = @(Get-Cim Win32_PhysicalMemory)
        $total = [double]$os.TotalVisibleMemorySize * 1KB
        $free = [double]$os.FreePhysicalMemory * 1KB
        $installed = [double]0
        foreach ($s in $sticks) { $installed += [double]$s.Capacity }
        if ($installed -gt 0) { Add-Row 'Installed' "$(Format-Size $installed) ($(Format-Size $total) usable)" } else { Add-Row 'Usable' (Format-Size $total) }
        if ($total -gt 0) { Add-Row 'In use' "$(Format-Size ($total - $free)) of $(Format-Size $total)" (100 * ($total - $free) / $total) }
        $types = @{ 20 = 'DDR'; 21 = 'DDR2'; 24 = 'DDR3'; 26 = 'DDR4'; 27 = 'LPDDR'; 28 = 'LPDDR2'; 29 = 'LPDDR3'; 30 = 'LPDDR4'; 34 = 'DDR5'; 35 = 'LPDDR5' }
        $slots = 0
        foreach ($a in (Get-Cim Win32_PhysicalMemoryArray)) { if ($a.Use -eq 3) { $slots += [int]$a.MemoryDevices } }
        if ($slots -ge $sticks.Count -and $sticks.Count -gt 0) { Add-Row 'Slots' "$($sticks.Count) of $slots used" }
        $n = 0
        foreach ($s in $sticks) {
            $n++
            $speed = if ($s.ConfiguredClockSpeed) { $s.ConfiguredClockSpeed } else { $s.Speed }
            $parts = @((Format-Size ([double]$s.Capacity)), $types[[int]$s.SMBIOSMemoryType], $(if ($speed) { "$speed MT/s" }), (Get-RealText $s.Manufacturer), (Get-RealText $s.PartNumber))
            Add-Row "Module $n" (($parts | Where-Object { $_ }) -join ' ')
        }
    }

    Add-Section 'Graphics' 1 {
        # AdapterRAM stops at 4 GB, so read the real size from the driver's registry key
        $vram = @{}
        $class = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'
        foreach ($k in @(Get-ChildItem -LiteralPath $class -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -match '^\d{4}$' })) {
            $p = Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction SilentlyContinue
            if ($p -and $p.PSObject.Properties['HardwareInformation.qwMemorySize'] -and $p.PSObject.Properties['DriverDesc']) { $vram[$p.DriverDesc] = [double]$p.'HardwareInformation.qwMemorySize' }
        }
        foreach ($g in (Get-Cim Win32_VideoController)) {
            Add-Row 'Adapter' $g.Name
            $bytes = if ($vram[$g.Name]) { $vram[$g.Name] } else { [double]$g.AdapterRAM }
            if ($bytes -gt 0) { Add-Row 'Video memory' (Format-Size $bytes) }
            Add-Row 'Driver' "$($g.DriverVersion)$(if ($g.DriverDate) { ' (' + ([datetime]$g.DriverDate).ToString('yyyy-MM-dd') + ')' })"
            if ($g.CurrentHorizontalResolution) { Add-Row 'Display' "$($g.CurrentHorizontalResolution) x $($g.CurrentVerticalResolution)$(if ($g.CurrentRefreshRate -gt 1) { ", $($g.CurrentRefreshRate) Hz" })" }
        }
    }

    Add-Section 'Storage' 1 {
        $listed = 0
        try {
            $media = @{ 3 = 'HDD'; 4 = 'SSD'; 5 = 'SCM' }
            $bus = @{ 3 = 'ATA'; 7 = 'USB'; 8 = 'RAID'; 10 = 'SAS'; 11 = 'SATA'; 12 = 'SD card'; 13 = 'MMC'; 14 = 'Virtual'; 15 = 'Virtual file'; 16 = 'Storage Spaces'; 17 = 'NVMe' }
            $health = @{ 0 = 'healthy'; 1 = 'WARNING'; 2 = 'UNHEALTHY' }
            foreach ($d in (Get-Cim MSFT_PhysicalDisk 'root/Microsoft/Windows/Storage' | Sort-Object { [int]$_.DeviceId })) {
                $parts = @((Format-Size ([double]$d.Size)), $bus[[int]$d.BusType], $media[[int]$d.MediaType], $health[[int]$d.HealthStatus])
                Add-Row "Disk $($d.DeviceId)" "$(([string]$d.FriendlyName).Trim())`n$(($parts | Where-Object { $_ }) -join ', ')"
                $listed++
            }
        } catch { $listed = 0 }
        if ($listed -eq 0) {
            foreach ($d in (Get-Cim Win32_DiskDrive | Sort-Object Index)) { Add-Row "Disk $($d.Index)" "$(([string]$d.Model).Trim())`n$(Format-Size ([double]$d.Size))" }
        }
        foreach ($v in [IO.DriveInfo]::GetDrives()) {
            if (@([IO.DriveType]::Fixed, [IO.DriveType]::Removable) -notcontains $v.DriveType -or -not $v.IsReady -or $v.TotalSize -le 0) { continue }
            $label = if ($v.VolumeLabel) { "$($v.VolumeLabel), " } else { '' }
            Add-Row "Drive $($v.Name.TrimEnd('\'))" "$(Format-Size $v.AvailableFreeSpace) free of $(Format-Size $v.TotalSize) ($label$($v.DriveFormat))" (100 * ($v.TotalSize - $v.AvailableFreeSpace) / $v.TotalSize)
        }
    }

    # One section per connected network adapter; the one with a gateway first
    $adapters = @()
    try {
        $adapters = @([Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() | Where-Object { $_.OperationalStatus -eq 'Up' -and $_.NetworkInterfaceType -ne 'Loopback' } | ForEach-Object {
            $ip = $_.GetIPProperties()
            $v4 = @($ip.UnicastAddresses | Where-Object { $_.Address.AddressFamily -eq 'InterNetwork' })
            if ($v4.Count) {
                $gateway = @($ip.GatewayAddresses | Where-Object { $_.Address.AddressFamily -eq 'InterNetwork' -and "$($_.Address)" -ne '0.0.0.0' } | ForEach-Object { "$($_.Address)" })
                [PSCustomObject]@{ Nic = $_; Ip = $ip; V4 = $v4; Gateway = $gateway; Order = $(if ($gateway.Count) { 0 } else { 1 }) }
            }
        } | Sort-Object Order)
    } catch { }
    if ($adapters.Count -eq 0) { Add-Section 'Network' 1 { Add-Row 'Status' 'No network connection found' } }
    foreach ($a in $adapters) {
        Add-Section "Network: $($a.Nic.Name)" 1 {
            Add-Row 'Adapter' $a.Nic.Description
            # An unknown speed is reported as -1 or as a huge number
            if ($a.Nic.Speed -ge 1e12) { } elseif ($a.Nic.Speed -ge 1e9) { Add-Row 'Link speed' (($a.Nic.Speed / 1e9).ToString('0.#', $inv) + ' Gbps') } elseif ($a.Nic.Speed -ge 1e6) { Add-Row 'Link speed' (($a.Nic.Speed / 1e6).ToString('0', $inv) + ' Mbps') }
            Add-Row 'IPv4 address' (($a.V4 | ForEach-Object { "$($_.Address)/$($_.PrefixLength)" }) -join "`n") -Private
            $v6 = @($a.Ip.UnicastAddresses | Where-Object { $_.Address.AddressFamily -eq 'InterNetworkV6' -and -not $_.Address.IsIPv6LinkLocal } | ForEach-Object { "$($_.Address)" })
            Add-Row 'IPv6 address' ($v6 -join "`n") -Private
            Add-Row 'Gateway' ($a.Gateway -join "`n") -Private
            Add-Row 'DNS servers' (($a.Ip.DnsAddresses | Where-Object { -not $_.IsIPv6SiteLocal } | ForEach-Object { "$_" }) -join "`n") -Private
            $mac = [string]$a.Nic.GetPhysicalAddress()
            if ($mac.Length -eq 12) { Add-Row 'MAC address' (($mac -replace '(..)(?!$)', '$1-')) -Private }
        }
    }
    return [PSCustomObject]@{ Sections = $sections.ToArray(); Time = Get-Date }
}

function ConvertTo-SpecText {
    <#
    .SYNOPSIS
    Turn the sections of a spec scan into plain text for the clipboard.

    .PARAMETER IncludePrivate
    Also write the serial number and the network addresses.
    #>
    [OutputType([string])]
    param([object[]]$Sections, [switch]$IncludePrivate)
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($s in $Sections) {
        $shown = @($s.Rows | Where-Object { $IncludePrivate -or -not $_.IsPrivate })
        if ($shown.Count -eq 0) { continue }
        if ($lines.Count) { $lines.Add('') }
        $lines.Add($s.Title)
        foreach ($r in $shown) { $lines.Add(('  {0}: {1}' -f $r.Label, ($r.Value -replace '\r?\n', ', '))) }
    }
    return $lines -join "`r`n"
}
# ==============================================================================
# BUILT-IN CATALOG
# ==============================================================================
$EmbeddedCatalogJson = @'
{
  "schema_version": 1,
  "description": "App catalog for Windows Software Batch Installer. Edit this file to add, remove or regroup apps; the script reads it at start.",
  "apps": [
    {
      "id": "Anthropic.Claude",
      "name": "Claude",
      "manager": "winget",
      "source": "winget",
      "group": "AI & Assistants",
      "tags": [
        "ai",
        "assistant",
        "anthropic"
      ]
    },
    {
      "id": "Anthropic.ClaudeCode",
      "name": "Claude Code",
      "manager": "winget",
      "source": "winget",
      "group": "AI & Assistants",
      "tags": [
        "ai",
        "cli",
        "coding",
        "anthropic"
      ]
    },
    {
      "id": "XP8JNQFBQH6PVF",
      "name": "Perplexity",
      "manager": "winget",
      "source": "msstore",
      "group": "AI & Assistants",
      "tags": [
        "ai",
        "search",
        "assistant"
      ]
    },
    {
      "id": "9NT1R1C2HH7J",
      "name": "ChatGPT",
      "manager": "winget",
      "source": "msstore",
      "group": "AI & Assistants",
      "tags": [
        "ai",
        "assistant",
        "openai"
      ]
    },
    {
      "id": "OpenAI.Codex",
      "name": "Codex CLI",
      "manager": "winget",
      "source": "winget",
      "group": "AI & Assistants",
      "tags": [
        "ai",
        "cli",
        "coding",
        "openai"
      ]
    },
    {
      "id": "Anomaly.OpenCode",
      "name": "OpenCode",
      "manager": "winget",
      "source": "winget",
      "group": "AI & Assistants",
      "tags": [
        "ai",
        "cli",
        "coding"
      ]
    },
    {
      "id": "Brave.Brave",
      "name": "Brave",
      "manager": "winget",
      "source": "winget",
      "group": "Browsers & Web",
      "tags": [
        "browser",
        "privacy",
        "chromium"
      ]
    },
    {
      "id": "Google.Chrome",
      "name": "Google Chrome",
      "manager": "winget",
      "source": "winget",
      "group": "Browsers & Web",
      "tags": [
        "browser",
        "google",
        "chromium"
      ]
    },
    {
      "id": "Google.Chrome.EXE",
      "name": "Google Chrome (EXE)",
      "manager": "winget",
      "source": "winget",
      "group": "Browsers & Web",
      "tags": [
        "browser",
        "google",
        "standalone"
      ]
    },
    {
      "id": "Mozilla.Firefox",
      "name": "Mozilla Firefox (en-US)",
      "manager": "winget",
      "source": "winget",
      "group": "Browsers & Web",
      "tags": [
        "browser",
        "mozilla",
        "open-source"
      ]
    },
    {
      "id": "Mozilla.Firefox.ESR",
      "name": "Mozilla Firefox ESR (en-US)",
      "manager": "winget",
      "source": "winget",
      "group": "Browsers & Web",
      "tags": [
        "browser",
        "mozilla",
        "enterprise"
      ]
    },
    {
      "id": "MullvadVPN.MullvadBrowser",
      "name": "Mullvad Browser",
      "manager": "winget",
      "source": "winget",
      "group": "Browsers & Web",
      "tags": [
        "browser",
        "privacy",
        "tor-like"
      ]
    },
    {
      "id": "AdGuard.AdGuard",
      "name": "AdGuard",
      "manager": "winget",
      "source": "winget",
      "group": "Browsers & Web",
      "tags": [
        "adblock",
        "privacy",
        "dns"
      ]
    },
    {
      "id": "Hibbiki.Chromium",
      "name": "Chromium",
      "manager": "winget",
      "source": "winget",
      "group": "Browsers & Web",
      "tags": [
        "browser",
        "chromium",
        "open-source"
      ]
    },
    {
      "id": "LibreWolf.LibreWolf",
      "name": "LibreWolf",
      "manager": "winget",
      "source": "winget",
      "group": "Browsers & Web",
      "tags": [
        "browser",
        "privacy",
        "firefox"
      ]
    },
    {
      "id": "TorProject.TorBrowser",
      "name": "Tor Browser",
      "manager": "winget",
      "source": "winget",
      "group": "Browsers & Web",
      "tags": [
        "browser",
        "privacy",
        "tor"
      ]
    },
    {
      "id": "eloston.ungoogled-chromium",
      "name": "Ungoogled Chromium",
      "manager": "winget",
      "source": "winget",
      "group": "Browsers & Web",
      "tags": [
        "browser",
        "privacy",
        "chromium"
      ]
    },
    {
      "id": "Waterfox.Waterfox",
      "name": "Waterfox",
      "manager": "winget",
      "source": "winget",
      "group": "Browsers & Web",
      "tags": [
        "browser",
        "privacy",
        "firefox"
      ]
    },
    {
      "id": "Zen-Team.Zen-Browser",
      "name": "Zen Browser",
      "manager": "winget",
      "source": "winget",
      "group": "Browsers & Web",
      "tags": [
        "browser",
        "privacy",
        "firefox"
      ]
    },
    {
      "id": "CocCoc.CocCoc",
      "name": "Coc Coc",
      "manager": "winget",
      "source": "winget",
      "group": "Browsers & Web",
      "tags": [
        "browser",
        "chromium",
        "vietnamese"
      ],
      "note": "winget installs an older build; the browser updates itself after install"
    },
    {
      "id": "Discord.Discord",
      "name": "Discord",
      "manager": "winget",
      "source": "winget",
      "group": "Communication & Social",
      "tags": [
        "chat",
        "voice",
        "gaming"
      ]
    },
    {
      "id": "Telegram.TelegramDesktop",
      "name": "Telegram Desktop",
      "manager": "winget",
      "source": "winget",
      "group": "Communication & Social",
      "tags": [
        "chat",
        "messaging",
        "cloud"
      ]
    },
    {
      "id": "VNGCorp.Zalo",
      "name": "Zalo",
      "manager": "winget",
      "source": "winget",
      "group": "Communication & Social",
      "tags": [
        "chat",
        "messaging",
        "vietnam"
      ]
    },
    {
      "id": "Microsoft.Teams",
      "name": "Microsoft Teams",
      "manager": "winget",
      "source": "winget",
      "group": "Communication & Social",
      "tags": [
        "work",
        "meeting",
        "microsoft"
      ],
      "note": "Current Teams app; replaces Teams classic"
    },
    {
      "id": "Mozilla.Thunderbird",
      "name": "Mozilla Thunderbird (en-US)",
      "manager": "winget",
      "source": "winget",
      "group": "Communication & Social",
      "tags": [
        "email",
        "client",
        "open-source"
      ]
    },
    {
      "id": "Mozilla.Thunderbird.ESR",
      "name": "Mozilla Thunderbird ESR (en-US)",
      "manager": "winget",
      "source": "winget",
      "group": "Communication & Social",
      "tags": [
        "email",
        "client",
        "enterprise"
      ]
    },
    {
      "id": "Proton.ProtonMail",
      "name": "Proton Mail",
      "manager": "winget",
      "source": "winget",
      "group": "Communication & Social",
      "tags": [
        "email",
        "privacy",
        "encrypted"
      ]
    },
    {
      "id": "Proton.ProtonMailBridge",
      "name": "Proton Mail Bridge",
      "manager": "winget",
      "source": "winget",
      "group": "Communication & Social",
      "tags": [
        "email",
        "imap",
        "privacy"
      ]
    },
    {
      "id": "Tutanota.Tutanota",
      "name": "Tutanota Desktop",
      "manager": "winget",
      "source": "winget",
      "group": "Communication & Social",
      "tags": [
        "email",
        "privacy",
        "encrypted"
      ]
    },
    {
      "id": "Ferdium.Ferdium",
      "name": "Ferdium",
      "manager": "winget",
      "source": "winget",
      "group": "Communication & Social",
      "tags": [
        "messaging",
        "workspace",
        "open-source"
      ]
    },
    {
      "id": "Zoom.Zoom",
      "name": "Zoom Workplace",
      "manager": "winget",
      "source": "winget",
      "group": "Communication & Social",
      "tags": [
        "work",
        "meeting",
        "video"
      ]
    },
    {
      "id": "Microsoft.Teams.Classic",
      "name": "Microsoft Teams classic",
      "manager": "winget",
      "source": "winget",
      "group": "Communication & Social",
      "tags": [
        "work",
        "meeting",
        "microsoft",
        "legacy"
      ],
      "note": "Retired by Microsoft in 2025; use Microsoft Teams instead"
    },
    {
      "id": "Rakuten.Viber",
      "name": "Viber",
      "manager": "winget",
      "source": "winget",
      "group": "Communication & Social",
      "tags": [
        "chat",
        "voice",
        "messaging"
      ]
    },
    {
      "id": "9NKSQGP7F2NH",
      "name": "WhatsApp",
      "manager": "winget",
      "source": "msstore",
      "group": "Communication & Social",
      "tags": [
        "chat",
        "messaging",
        "meta"
      ]
    },
    {
      "id": "Microsoft.VisualStudioCode",
      "name": "Microsoft Visual Studio Code",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "editor",
        "ide",
        "microsoft"
      ]
    },
    {
      "id": "VSCodium.VSCodium",
      "name": "VSCodium",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "editor",
        "ide",
        "open-source"
      ]
    },
    {
      "id": "Google.Antigravity",
      "name": "Antigravity",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "ide",
        "ai",
        "google"
      ]
    },
    {
      "id": "Microsoft.VisualStudio.Community",
      "name": "Visual Studio Community 2026",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "ide",
        "dotnet",
        "cpp"
      ]
    },
    {
      "id": "Microsoft.VisualStudio.Professional",
      "name": "Visual Studio Professional 2026",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "ide",
        "dotnet",
        "enterprise",
        "paid"
      ],
      "paid": true
    },
    {
      "id": "Microsoft.VisualStudio.Enterprise",
      "name": "Visual Studio Enterprise 2026",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "ide",
        "dotnet",
        "enterprise",
        "paid"
      ],
      "paid": true
    },
    {
      "id": "Microsoft.VisualStudio.2022.Community",
      "name": "Visual Studio Community 2022",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "ide",
        "dotnet",
        "cpp"
      ]
    },
    {
      "id": "Microsoft.VisualStudio.2022.Professional",
      "name": "Visual Studio Professional 2022",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "ide",
        "dotnet",
        "enterprise",
        "paid"
      ],
      "paid": true
    },
    {
      "id": "Microsoft.VisualStudio.2022.Enterprise",
      "name": "Visual Studio Enterprise 2022",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "ide",
        "dotnet",
        "enterprise",
        "paid"
      ],
      "paid": true
    },
    {
      "id": "Microsoft.VisualStudio.2019.Professional",
      "name": "Visual Studio Professional 2019",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "ide",
        "legacy",
        "dotnet",
        "paid"
      ],
      "paid": true,
      "note": "Vendor support has ended; install only for older apps that need it"
    },
    {
      "id": "Microsoft.VisualStudio.2019.Enterprise",
      "name": "Visual Studio Enterprise 2019",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "ide",
        "legacy",
        "dotnet",
        "paid"
      ],
      "paid": true,
      "note": "Vendor support has ended; install only for older apps that need it"
    },
    {
      "id": "Microsoft.VisualStudio.2017.Enterprise",
      "name": "Visual Studio Enterprise 2017",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "ide",
        "legacy",
        "dotnet",
        "paid"
      ],
      "paid": true,
      "note": "Vendor support has ended; install only for older apps that need it"
    },
    {
      "id": "Git.Git",
      "name": "Git",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "vcs",
        "cli",
        "git"
      ]
    },
    {
      "id": "GitHub.GitHubDesktop",
      "name": "GitHub Desktop",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "vcs",
        "gui",
        "git"
      ]
    },
    {
      "id": "Docker.DockerDesktop",
      "name": "Docker Desktop",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "containers",
        "devops",
        "virtualization"
      ]
    },
    {
      "id": "Microsoft.WSL",
      "name": "Windows Subsystem for Linux",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "linux",
        "cli",
        "virtualization"
      ]
    },
    {
      "id": "Microsoft.WindowsTerminal",
      "name": "Windows Terminal",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "terminal",
        "cli",
        "shell"
      ]
    },
    {
      "id": "OpenJS.NodeJS",
      "name": "Node.js",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "javascript",
        "runtime",
        "web"
      ]
    },
    {
      "id": "OpenJS.NodeJS.LTS",
      "name": "Node.js (LTS)",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "javascript",
        "runtime",
        "lts"
      ]
    },
    {
      "id": "9NQ7512CXL7T",
      "name": "Python Install Manager",
      "manager": "winget",
      "source": "msstore",
      "group": "Development & IDEs",
      "tags": [
        "python",
        "runtime",
        "manager"
      ]
    },
    {
      "id": "astral-sh.uv",
      "name": "uv",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "python",
        "package-manager",
        "cli"
      ]
    },
    {
      "id": "absfuyu",
      "name": "Absfuyu",
      "manager": "pip",
      "source": "pip",
      "group": "Development & IDEs",
      "tags": [
        "python",
        "pip",
        "library"
      ]
    },
    {
      "id": "Postman.Postman",
      "name": "Postman",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "api",
        "testing",
        "http"
      ]
    },
    {
      "id": "Telerik.Fiddler.Classic",
      "name": "Progress Telerik Fiddler Classic",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "proxy",
        "debugging",
        "network"
      ]
    },
    {
      "id": "DevToys-app.DevToys",
      "name": "DevToys",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "utilities",
        "encoding",
        "json"
      ]
    },
    {
      "id": "DBeaver.DBeaver.Community",
      "name": "DBeaver",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "database",
        "sql",
        "gui"
      ]
    },
    {
      "id": "DBBrowserForSQLite.DBBrowserForSQLite",
      "name": "DB Browser for SQLite",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "database",
        "sqlite",
        "gui"
      ]
    },
    {
      "id": "PostgreSQL.pgAdmin",
      "name": "pgAdmin 4",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "database",
        "postgres",
        "sql"
      ]
    },
    {
      "id": "Puppet.puppet-agent",
      "name": "Puppet Agent",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "devops",
        "automation",
        "config"
      ]
    },
    {
      "id": "Emurasoft.EmEditor",
      "name": "EmEditor",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "text-editor",
        "large-files",
        "csv",
        "paid"
      ],
      "paid": true
    },
    {
      "id": "Notepad++.Notepad++",
      "name": "Notepad++",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "text-editor",
        "lightweight",
        "open-source"
      ]
    },
    {
      "id": "Rustlang.Rustup",
      "name": "Rustup (Rust toolchain installer)",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "rust",
        "toolchain",
        "cli"
      ]
    },
    {
      "id": "cyberchef",
      "name": "CyberChef",
      "manager": "choco",
      "source": "chocolatey",
      "group": "Development & IDEs",
      "tags": [
        "dev",
        "data",
        "security",
        "chocolatey"
      ],
      "note": "Encode, decode and analyse data in the browser (GCHQ). Installed with Chocolatey."
    },
    {
      "id": "Kitware.CMake",
      "name": "CMake",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "build",
        "c++",
        "cli"
      ]
    },
    {
      "id": "Neovim.Neovim",
      "name": "Neovim",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "editor",
        "vim",
        "terminal"
      ]
    },
    {
      "id": "JanDeDobbeleer.OhMyPosh",
      "name": "Oh My Posh",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "prompt",
        "shell",
        "terminal"
      ]
    },
    {
      "id": "Starship.Starship",
      "name": "Starship",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "prompt",
        "shell",
        "terminal"
      ]
    },
    {
      "id": "Rustlang.Rust.MSVC",
      "name": "Rust (MSVC)",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "rust",
        "compiler",
        "language"
      ],
      "note": "Fixed toolchain; Rustup (already in the list) manages and updates toolchains instead"
    },
    {
      "id": "Microsoft.NuGet",
      "name": "NuGet CLI",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "dotnet",
        "package-manager",
        "cli"
      ]
    },
    {
      "id": "Microsoft.PowerShell",
      "name": "PowerShell 7",
      "manager": "winget",
      "source": "winget",
      "group": "Development & IDEs",
      "tags": [
        "shell",
        "scripting",
        "microsoft"
      ]
    },
    {
      "id": "Bitwarden.Bitwarden",
      "name": "Bitwarden",
      "manager": "winget",
      "source": "winget",
      "group": "Security & Privacy",
      "tags": [
        "password-manager",
        "cloud",
        "open-source"
      ]
    },
    {
      "id": "KeePassXCTeam.KeePassXC",
      "name": "KeePassXC",
      "manager": "winget",
      "source": "winget",
      "group": "Security & Privacy",
      "tags": [
        "password-manager",
        "offline",
        "open-source"
      ]
    },
    {
      "id": "Proton.ProtonPass",
      "name": "Proton Pass",
      "manager": "winget",
      "source": "winget",
      "group": "Security & Privacy",
      "tags": [
        "password-manager",
        "privacy",
        "proton"
      ]
    },
    {
      "id": "ente-io.auth-desktop",
      "name": "Ente Auth",
      "manager": "winget",
      "source": "winget",
      "group": "Security & Privacy",
      "tags": [
        "2fa",
        "totp",
        "security"
      ]
    },
    {
      "id": "Cryptomator.Cryptomator",
      "name": "Cryptomator",
      "manager": "winget",
      "source": "winget",
      "group": "Security & Privacy",
      "tags": [
        "encryption",
        "cloud",
        "vault"
      ]
    },
    {
      "id": "IDRIX.VeraCrypt",
      "name": "VeraCrypt",
      "manager": "winget",
      "source": "winget",
      "group": "Security & Privacy",
      "tags": [
        "encryption",
        "disk",
        "vault"
      ]
    },
    {
      "id": "Safing.Portmaster",
      "name": "Portmaster",
      "manager": "winget",
      "source": "winget",
      "group": "Security & Privacy",
      "tags": [
        "firewall",
        "privacy",
        "dns"
      ]
    },
    {
      "id": "Sandboxie.Plus",
      "name": "Sandboxie-Plus",
      "manager": "winget",
      "source": "winget",
      "group": "Security & Privacy",
      "tags": [
        "sandbox",
        "isolation",
        "open-source"
      ]
    },
    {
      "id": "Sandboxie.Classic",
      "name": "Sandboxie Classic",
      "manager": "winget",
      "source": "winget",
      "group": "Security & Privacy",
      "tags": [
        "sandbox",
        "isolation",
        "open-source"
      ]
    },
    {
      "id": "Tailscale.Tailscale",
      "name": "Tailscale",
      "manager": "winget",
      "source": "winget",
      "group": "Networking & Remote Access",
      "tags": [
        "vpn",
        "mesh",
        "wireguard"
      ]
    },
    {
      "id": "Netbird.Netbird",
      "name": "Netbird",
      "manager": "winget",
      "source": "winget",
      "group": "Networking & Remote Access",
      "tags": [
        "vpn",
        "mesh",
        "open-source"
      ]
    },
    {
      "id": "WireGuard.WireGuard",
      "name": "WireGuard",
      "manager": "winget",
      "source": "winget",
      "group": "Networking & Remote Access",
      "tags": [
        "vpn",
        "tunnel",
        "networking"
      ]
    },
    {
      "id": "Proton.ProtonVPN",
      "name": "Proton VPN",
      "manager": "winget",
      "source": "winget",
      "group": "Networking & Remote Access",
      "tags": [
        "vpn",
        "privacy",
        "proton"
      ]
    },
    {
      "id": "Initex.YogaDNS",
      "name": "YogaDNS",
      "manager": "winget",
      "source": "winget",
      "group": "Networking & Remote Access",
      "tags": [
        "dns",
        "doh",
        "networking"
      ]
    },
    {
      "id": "Famatech.AdvancedIPScanner",
      "name": "Advanced IP Scanner",
      "manager": "winget",
      "source": "winget",
      "group": "Networking & Remote Access",
      "tags": [
        "lan",
        "scanner",
        "network"
      ]
    },
    {
      "id": "RustDesk.RustDesk",
      "name": "RustDesk",
      "manager": "winget",
      "source": "winget",
      "group": "Networking & Remote Access",
      "tags": [
        "remote-desktop",
        "self-hosted",
        "open-source"
      ]
    },
    {
      "id": "Parsec.Parsec",
      "name": "Parsec",
      "manager": "winget",
      "source": "winget",
      "group": "Networking & Remote Access",
      "tags": [
        "remote-desktop",
        "low-latency",
        "gaming"
      ]
    },
    {
      "id": "DucFabulous.UltraViewer",
      "name": "UltraViewer",
      "manager": "winget",
      "source": "winget",
      "group": "Networking & Remote Access",
      "tags": [
        "remote-desktop",
        "support",
        "vietnam"
      ]
    },
    {
      "id": "LocalSend.LocalSend",
      "name": "LocalSend",
      "manager": "winget",
      "source": "winget",
      "group": "Networking & Remote Access",
      "tags": [
        "file-transfer",
        "lan",
        "cross-platform"
      ]
    },
    {
      "id": "Tonec.InternetDownloadManager",
      "name": "Internet Download Manager",
      "manager": "winget",
      "source": "winget",
      "group": "Networking & Remote Access",
      "tags": [
        "downloader",
        "accelerator",
        "http",
        "paid"
      ],
      "paid": true
    },
    {
      "id": "AhmedNefzaoui.MisterDownloadManager",
      "name": "Mister Download Manager",
      "manager": "winget",
      "source": "winget",
      "group": "Networking & Remote Access",
      "tags": [
        "downloader",
        "open-source",
        "http"
      ]
    },
    {
      "id": "qBittorrent.qBittorrent",
      "name": "qBittorrent",
      "manager": "winget",
      "source": "winget",
      "group": "Networking & Remote Access",
      "tags": [
        "torrent",
        "p2p",
        "open-source"
      ]
    },
    {
      "id": "Microsoft.Sysinternals.TCPView",
      "name": "TCPView",
      "manager": "winget",
      "source": "winget",
      "group": "Networking & Remote Access",
      "tags": [
        "network",
        "sysinternals",
        "connections"
      ]
    },
    {
      "id": "Microsoft.Sysinternals.RDCMan",
      "name": "Remote Desktop Connection Manager",
      "manager": "winget",
      "source": "winget",
      "group": "Networking & Remote Access",
      "tags": [
        "rdp",
        "remote",
        "sysinternals"
      ]
    },
    {
      "id": "Insecure.Nmap",
      "name": "Nmap",
      "manager": "winget",
      "source": "winget",
      "group": "Networking & Remote Access",
      "tags": [
        "network",
        "scanner",
        "security"
      ]
    },
    {
      "id": "OpenVPNTechnologies.OpenVPNConnect",
      "name": "OpenVPN Connect",
      "manager": "winget",
      "source": "winget",
      "group": "Networking & Remote Access",
      "tags": [
        "vpn",
        "openvpn",
        "client"
      ]
    },
    {
      "id": "VideoLAN.VLC",
      "name": "VLC media player",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "video",
        "player",
        "codecs"
      ]
    },
    {
      "id": "CodecGuide.K-LiteCodecPack.Standard",
      "name": "K-Lite Codec Pack Standard",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "codecs",
        "video",
        "mpc-hc"
      ]
    },
    {
      "id": "9P4CLT2RJ1RS",
      "name": "MusicBee",
      "manager": "winget",
      "source": "msstore",
      "group": "Multimedia & Graphics",
      "tags": [
        "audio",
        "music",
        "player"
      ]
    },
    {
      "id": "PeterPawlowski.foobar2000",
      "name": "foobar2000",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "audio",
        "music",
        "lightweight"
      ]
    },
    {
      "id": "Spotify.Spotify",
      "name": "Spotify",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "music",
        "streaming",
        "audio"
      ]
    },
    {
      "id": "Audacity.Audacity",
      "name": "Audacity",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "audio",
        "editor",
        "recording"
      ]
    },
    {
      "id": "VB-Audio.Voicemeeter",
      "name": "Voicemeeter",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "audio",
        "mixer",
        "virtual-audio"
      ]
    },
    {
      "id": "VB-Audio.Voicemeeter.Banana",
      "name": "Voicemeeter Banana",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "audio",
        "mixer",
        "virtual-audio"
      ]
    },
    {
      "id": "VB-Audio.Voicemeeter.Potato",
      "name": "Voicemeeter Potato",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "audio",
        "mixer",
        "virtual-audio"
      ]
    },
    {
      "id": "File-New-Project.EarTrumpet",
      "name": "EarTrumpet",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "audio",
        "volume",
        "tray"
      ]
    },
    {
      "id": "Musescore.Musescore",
      "name": "MuseScore",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "music",
        "notation",
        "sheet-music"
      ]
    },
    {
      "id": "OBSProject.OBSStudio",
      "name": "OBS Studio",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "streaming",
        "screen-recording",
        "video"
      ]
    },
    {
      "id": "KDE.Kdenlive",
      "name": "Kdenlive",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "video-editor",
        "open-source",
        "kde"
      ]
    },
    {
      "id": "Natron.Natron",
      "name": "Natron",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "vfx",
        "compositing",
        "video"
      ]
    },
    {
      "id": "Gyan.FFmpeg",
      "name": "FFmpeg",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "video",
        "cli",
        "transcode"
      ]
    },
    {
      "id": "HandBrake.HandBrake",
      "name": "HandBrake",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "video",
        "transcode",
        "encoder"
      ]
    },
    {
      "id": "MoritzBunkus.MKVToolNix",
      "name": "MKVToolNix",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "video",
        "mkv",
        "muxing"
      ]
    },
    {
      "id": "Aegisub.Aegisub",
      "name": "Aegisub",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "subtitles",
        "ass",
        "video"
      ]
    },
    {
      "id": "Nikse.SubtitleEdit",
      "name": "Subtitle Edit",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "subtitles",
        "srt",
        "ocr"
      ]
    },
    {
      "id": "BlenderFoundation.Blender",
      "name": "blender",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "3d",
        "modeling",
        "rendering"
      ]
    },
    {
      "id": "Canva.Affinity",
      "name": "Affinity",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "design",
        "photo",
        "vector"
      ]
    },
    {
      "id": "GIMP.GIMP.3",
      "name": "GIMP",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "image-editor",
        "raster",
        "open-source"
      ]
    },
    {
      "id": "Inkscape.Inkscape",
      "name": "Inkscape",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "vector",
        "svg",
        "design"
      ]
    },
    {
      "id": "RawTherapee.RawTherapee",
      "name": "RawTherapee",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "photo",
        "raw",
        "photography"
      ]
    },
    {
      "id": "KDE.digiKam",
      "name": "digiKam",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "photo-manager",
        "dam",
        "photography"
      ]
    },
    {
      "id": "ente-io.photos-desktop",
      "name": "ente",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "photos",
        "cloud",
        "encrypted"
      ]
    },
    {
      "id": "DuongDieuPhap.ImageGlass",
      "name": "ImageGlass",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "image-viewer",
        "lightweight",
        "open-source"
      ]
    },
    {
      "id": "ThioJoe.SvgThumbnailExtension",
      "name": "Thio's SVG Thumbnail Extension",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "explorer",
        "svg",
        "shell-extension"
      ]
    },
    {
      "id": "9MVZQVXJBQ9V",
      "name": "AV1 Video Extension",
      "manager": "winget",
      "source": "msstore",
      "group": "Multimedia & Graphics",
      "tags": [
        "codec",
        "windows",
        "av1"
      ]
    },
    {
      "id": "9N4D0MSMP0PT",
      "name": "VP9 Video Extensions",
      "manager": "winget",
      "source": "msstore",
      "group": "Multimedia & Graphics",
      "tags": [
        "codec",
        "windows",
        "vp9"
      ]
    },
    {
      "id": "9N5TDP8VCMHS",
      "name": "Web Media Extensions",
      "manager": "winget",
      "source": "msstore",
      "group": "Multimedia & Graphics",
      "tags": [
        "codec",
        "windows",
        "ogg"
      ]
    },
    {
      "id": "9N95Q1ZZPMH4",
      "name": "MPEG-2 Video Extension",
      "manager": "winget",
      "source": "msstore",
      "group": "Multimedia & Graphics",
      "tags": [
        "codec",
        "windows",
        "mpeg2"
      ]
    },
    {
      "id": "9PB0TRCNRHFX",
      "name": "AVC Encoder Video Extension",
      "manager": "winget",
      "source": "msstore",
      "group": "Multimedia & Graphics",
      "tags": [
        "codec",
        "windows",
        "h264"
      ]
    },
    {
      "id": "9MZPRTH5C0TB",
      "name": "JPEG XL Image Extension",
      "manager": "winget",
      "source": "msstore",
      "group": "Multimedia & Graphics",
      "tags": [
        "codec",
        "image",
        "jxl"
      ]
    },
    {
      "id": "9PG2DK419DRG",
      "name": "WebP Image Extension",
      "manager": "winget",
      "source": "msstore",
      "group": "Multimedia & Graphics",
      "tags": [
        "codec",
        "image",
        "webp"
      ]
    },
    {
      "id": "9PMMSR1CGPWG",
      "name": "HEIF Image Extension",
      "manager": "winget",
      "source": "msstore",
      "group": "Multimedia & Graphics",
      "tags": [
        "codec",
        "image",
        "heif"
      ]
    },
    {
      "id": "CodecGuide.K-LiteCodecPack.Mega",
      "name": "K-Lite Mega Codec Pack",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "codecs",
        "video",
        "player"
      ]
    },
    {
      "id": "JannisX11.Blockbench",
      "name": "Blockbench",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "3d",
        "modeling",
        "minecraft"
      ]
    },
    {
      "id": "Apple.QuickTime",
      "name": "QuickTime",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "video",
        "player",
        "legacy"
      ],
      "note": "No security updates since 2016; install only if an old app needs it"
    },
    {
      "id": "vb-cable",
      "name": "VB-CABLE Virtual Audio Device",
      "manager": "choco",
      "source": "chocolatey",
      "group": "Multimedia & Graphics",
      "tags": [
        "audio",
        "driver",
        "chocolatey"
      ],
      "note": "Virtual audio cable driver. Windows may need a restart before it works. Installed with Chocolatey."
    },
    {
      "id": "AIMP.AIMP",
      "name": "AIMP",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "music",
        "player",
        "audio"
      ]
    },
    {
      "id": "AdrienAllard.FileConverter",
      "name": "File Converter",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "converter",
        "context-menu",
        "open-source"
      ]
    },
    {
      "id": "IrfanSkiljan.IrfanView",
      "name": "IrfanView",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "image-viewer",
        "photos",
        "lightweight"
      ]
    },
    {
      "id": "KDE.Krita",
      "name": "Krita",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "painting",
        "drawing",
        "open-source"
      ]
    },
    {
      "id": "shinchiro.mpv",
      "name": "mpv",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "video",
        "player",
        "open-source"
      ]
    },
    {
      "id": "dotPDN.PaintDotNet",
      "name": "Paint.NET",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "image-editor",
        "raster"
      ]
    },
    {
      "id": "ShareX.ShareX",
      "name": "ShareX",
      "manager": "winget",
      "source": "winget",
      "group": "Multimedia & Graphics",
      "tags": [
        "screenshot",
        "screen-recorder",
        "open-source"
      ]
    },
    {
      "id": "Microsoft.Office",
      "name": "Microsoft 365 Apps for enterprise",
      "manager": "winget",
      "source": "winget",
      "group": "Office & Documents",
      "tags": [
        "office",
        "word",
        "excel",
        "paid"
      ],
      "paid": true
    },
    {
      "id": "ONLYOFFICE.DesktopEditors",
      "name": "ONLYOFFICE Desktop Editors",
      "manager": "winget",
      "source": "winget",
      "group": "Office & Documents",
      "tags": [
        "office",
        "open-source",
        "docx"
      ]
    },
    {
      "id": "TheDocumentFoundation.LibreOffice",
      "name": "LibreOffice",
      "manager": "winget",
      "source": "winget",
      "group": "Office & Documents",
      "tags": [
        "office",
        "open-source",
        "suite"
      ]
    },
    {
      "id": "Microsoft.PowerBI",
      "name": "Microsoft PowerBI Desktop",
      "manager": "winget",
      "source": "winget",
      "group": "Office & Documents",
      "tags": [
        "bi",
        "analytics",
        "dashboard"
      ]
    },
    {
      "id": "Obsidian.Obsidian",
      "name": "Obsidian",
      "manager": "winget",
      "source": "winget",
      "group": "Office & Documents",
      "tags": [
        "notes",
        "markdown",
        "pkm"
      ]
    },
    {
      "id": "JohnMacFarlane.Pandoc",
      "name": "Pandoc",
      "manager": "winget",
      "source": "winget",
      "group": "Office & Documents",
      "tags": [
        "converter",
        "markdown",
        "cli"
      ]
    },
    {
      "id": "Typst.Typst",
      "name": "Typst",
      "manager": "winget",
      "source": "winget",
      "group": "Office & Documents",
      "tags": [
        "typesetting",
        "latex-alt",
        "pdf"
      ]
    },
    {
      "id": "TrackerSoftware.PDF-XChangeEditor",
      "name": "PDF-XChange Editor",
      "manager": "winget",
      "source": "winget",
      "group": "Office & Documents",
      "tags": [
        "pdf",
        "editor",
        "ocr"
      ]
    },
    {
      "id": "PDFArranger.PDFArranger",
      "name": "PDF Arranger",
      "manager": "winget",
      "source": "winget",
      "group": "Office & Documents",
      "tags": [
        "pdf",
        "merge",
        "split"
      ]
    },
    {
      "id": "KDE.Okular",
      "name": "Okular",
      "manager": "winget",
      "source": "winget",
      "group": "Office & Documents",
      "tags": [
        "pdf",
        "reader",
        "kde"
      ]
    },
    {
      "id": "SumatraPDF.SumatraPDF",
      "name": "SumatraPDF",
      "manager": "winget",
      "source": "winget",
      "group": "Office & Documents",
      "tags": [
        "pdf",
        "reader",
        "lightweight"
      ]
    },
    {
      "id": "calibre.calibre",
      "name": "calibre",
      "manager": "winget",
      "source": "winget",
      "group": "Office & Documents",
      "tags": [
        "ebook",
        "epub",
        "library"
      ]
    },
    {
      "id": "Amazon.Kindle",
      "name": "Amazon Kindle",
      "manager": "winget",
      "source": "winget",
      "group": "Office & Documents",
      "tags": [
        "ebook",
        "reader",
        "amazon"
      ]
    },
    {
      "id": "ciromattia.KCC",
      "name": "Kindle Comic Converter",
      "manager": "winget",
      "source": "winget",
      "group": "Office & Documents",
      "tags": [
        "ebook",
        "manga",
        "comic"
      ]
    },
    {
      "id": "Gramps.Gramps",
      "name": "GrampsAIO",
      "manager": "winget",
      "source": "winget",
      "group": "Office & Documents",
      "tags": [
        "genealogy",
        "family-tree",
        "research"
      ]
    },
    {
      "id": "tesseract-ocr.tesseract",
      "name": "Tesseract OCR",
      "manager": "winget",
      "source": "winget",
      "group": "Office & Documents",
      "tags": [
        "ocr",
        "cli",
        "open-source"
      ]
    },
    {
      "id": "officeribbonxeditor",
      "name": "Office RibbonX Editor",
      "manager": "choco",
      "source": "chocolatey",
      "group": "Office & Documents",
      "tags": [
        "office",
        "dev",
        "chocolatey"
      ],
      "note": "Edit the custom ribbon (customUI XML) inside Office files. Installed with Chocolatey."
    },
    {
      "id": "Adobe.Acrobat.Reader.64-bit",
      "name": "Adobe Acrobat Reader",
      "manager": "winget",
      "source": "winget",
      "group": "Office & Documents",
      "tags": [
        "pdf",
        "reader",
        "adobe"
      ]
    },
    {
      "id": "Foxit.FoxitReader",
      "name": "Foxit PDF Reader",
      "manager": "winget",
      "source": "winget",
      "group": "Office & Documents",
      "tags": [
        "pdf",
        "reader"
      ]
    },
    {
      "id": "Joplin.Joplin",
      "name": "Joplin",
      "manager": "winget",
      "source": "winget",
      "group": "Office & Documents",
      "tags": [
        "notes",
        "markdown",
        "sync"
      ]
    },
    {
      "id": "DigitalScholar.Zotero",
      "name": "Zotero",
      "manager": "winget",
      "source": "winget",
      "group": "Office & Documents",
      "tags": [
        "research",
        "citations",
        "references"
      ]
    },
    {
      "id": "Logseq.Logseq",
      "name": "Logseq",
      "manager": "winget",
      "source": "winget",
      "group": "Office & Documents",
      "tags": [
        "notes",
        "outliner",
        "pkm"
      ]
    },
    {
      "id": "Microsoft.PowerToys",
      "name": "PowerToys",
      "manager": "winget",
      "source": "winget",
      "group": "Productivity & Desktop",
      "tags": [
        "windows",
        "utilities",
        "microsoft"
      ]
    },
    {
      "id": "AutoHotkey.AutoHotkey",
      "name": "AutoHotkey",
      "manager": "winget",
      "source": "winget",
      "group": "Productivity & Desktop",
      "tags": [
        "automation",
        "scripting",
        "hotkeys"
      ]
    },
    {
      "id": "Espanso.Espanso",
      "name": "Espanso",
      "manager": "winget",
      "source": "winget",
      "group": "Productivity & Desktop",
      "tags": [
        "text-expander",
        "typing",
        "automation"
      ]
    },
    {
      "id": "ElementLabs.Bionic",
      "name": "Bionic",
      "manager": "winget",
      "source": "winget",
      "group": "Productivity & Desktop",
      "tags": [
        "reading",
        "focus",
        "accessibility"
      ]
    },
    {
      "id": "Ditto.Ditto",
      "name": "Ditto",
      "manager": "winget",
      "source": "winget",
      "group": "Productivity & Desktop",
      "tags": [
        "clipboard",
        "history",
        "productivity"
      ]
    },
    {
      "id": "PasteBar.PasteBar",
      "name": "PasteBar",
      "manager": "winget",
      "source": "winget",
      "group": "Productivity & Desktop",
      "tags": [
        "clipboard",
        "snippets",
        "productivity"
      ]
    },
    {
      "id": "voidtools.Everything",
      "name": "Everything",
      "manager": "winget",
      "source": "winget",
      "group": "Productivity & Desktop",
      "tags": [
        "search",
        "files",
        "instant"
      ]
    },
    {
      "id": "stnkl.EverythingToolbar",
      "name": "EverythingToolbar",
      "manager": "winget",
      "source": "winget",
      "group": "Productivity & Desktop",
      "tags": [
        "search",
        "taskbar",
        "everything"
      ]
    },
    {
      "id": "Bopsoft.Listary",
      "name": "Listary",
      "manager": "winget",
      "source": "winget",
      "group": "Productivity & Desktop",
      "tags": [
        "launcher",
        "search",
        "files"
      ]
    },
    {
      "id": "FilesCommunity.Files",
      "name": "Files - Stable",
      "manager": "winget",
      "source": "winget",
      "group": "Productivity & Desktop",
      "tags": [
        "file-manager",
        "explorer",
        "tabs"
      ]
    },
    {
      "id": "yorukot.superfile",
      "name": "superfile",
      "manager": "winget",
      "source": "winget",
      "group": "Productivity & Desktop",
      "tags": [
        "file-manager",
        "tui",
        "terminal"
      ]
    },
    {
      "id": "UniKey.UniKey",
      "name": "UniKey",
      "manager": "winget",
      "source": "winget",
      "group": "Productivity & Desktop",
      "tags": [
        "ime",
        "vietnamese",
        "keyboard"
      ]
    },
    {
      "id": "7zip.7zip",
      "name": "7-Zip",
      "manager": "winget",
      "source": "winget",
      "group": "Storage & Backup",
      "tags": [
        "archive",
        "zip",
        "compression"
      ]
    },
    {
      "id": "RARLab.WinRAR",
      "name": "WinRAR",
      "manager": "winget",
      "source": "winget",
      "group": "Storage & Backup",
      "tags": [
        "archive",
        "rar",
        "compression",
        "paid"
      ],
      "paid": true
    },
    {
      "id": "AOMEI.Backupper.Standard",
      "name": "AOMEI Backupper",
      "manager": "winget",
      "source": "winget",
      "group": "Storage & Backup",
      "tags": [
        "backup",
        "cloning",
        "recovery"
      ]
    },
    {
      "id": "Rclone.Rclone",
      "name": "Rclone",
      "manager": "winget",
      "source": "winget",
      "group": "Storage & Backup",
      "tags": [
        "cloud",
        "sync",
        "cli"
      ]
    },
    {
      "id": "WinFsp.WinFsp",
      "name": "WinFsp 2025",
      "manager": "winget",
      "source": "winget",
      "group": "Storage & Backup",
      "tags": [
        "filesystem",
        "mount",
        "driver"
      ]
    },
    {
      "id": "Microsoft.OneDrive",
      "name": "Microsoft OneDrive",
      "manager": "winget",
      "source": "winget",
      "group": "Storage & Backup",
      "tags": [
        "cloud",
        "sync",
        "microsoft"
      ]
    },
    {
      "id": "Proton.ProtonDrive",
      "name": "Proton Drive",
      "manager": "winget",
      "source": "winget",
      "group": "Storage & Backup",
      "tags": [
        "cloud",
        "sync",
        "encrypted"
      ]
    },
    {
      "id": "JAMSoftware.TreeSize.Free",
      "name": "TreeSize Free",
      "manager": "winget",
      "source": "winget",
      "group": "Storage & Backup",
      "tags": [
        "disk-space",
        "analyzer",
        "storage"
      ]
    },
    {
      "id": "qarmin.krokiet.vulkan",
      "name": "Krokiet",
      "manager": "winget",
      "source": "winget",
      "group": "Storage & Backup",
      "tags": [
        "duplicates",
        "cleaner",
        "rust"
      ]
    },
    {
      "id": "MiniTool.PartitionWizard.Free",
      "name": "MiniTool Partition Wizard Free",
      "manager": "winget",
      "source": "winget",
      "group": "Storage & Backup",
      "tags": [
        "partition",
        "disk",
        "formatting"
      ]
    },
    {
      "id": "Ventoy.Ventoy",
      "name": "Ventoy",
      "manager": "winget",
      "source": "winget",
      "group": "Storage & Backup",
      "tags": [
        "usb",
        "bootable",
        "iso"
      ]
    },
    {
      "id": "PowerSoftware.AnyBurn",
      "name": "AnyBurn",
      "manager": "winget",
      "source": "winget",
      "group": "Storage & Backup",
      "tags": [
        "iso",
        "disc",
        "burner"
      ]
    },
    {
      "id": "Google.GoogleDrive",
      "name": "Google Drive",
      "manager": "winget",
      "source": "winget",
      "group": "Storage & Backup",
      "tags": [
        "cloud",
        "sync",
        "google"
      ]
    },
    {
      "id": "M2Team.NanaZip",
      "name": "NanaZip",
      "manager": "winget",
      "source": "winget",
      "group": "Storage & Backup",
      "tags": [
        "archive",
        "zip",
        "compression"
      ]
    },
    {
      "id": "Giorgiotani.Peazip",
      "name": "PeaZip",
      "manager": "winget",
      "source": "winget",
      "group": "Storage & Backup",
      "tags": [
        "archive",
        "zip",
        "compression"
      ]
    },
    {
      "id": "Microsoft.Sysinternals.ProcessExplorer",
      "name": "Process Explorer",
      "manager": "winget",
      "source": "winget",
      "group": "System & Hardware",
      "tags": [
        "task-manager",
        "sysinternals",
        "debugging"
      ]
    },
    {
      "id": "HiBitSoftware.HiBitUninstaller",
      "name": "HiBit Uninstaller",
      "manager": "winget",
      "source": "winget",
      "group": "System & Hardware",
      "tags": [
        "uninstaller",
        "cleaner",
        "registry"
      ]
    },
    {
      "id": "GeekUninstaller.GeekUninstaller",
      "name": "Geek Uninstaller",
      "manager": "winget",
      "source": "winget",
      "group": "System & Hardware",
      "tags": [
        "uninstaller",
        "lightweight",
        "cleaner"
      ]
    },
    {
      "id": "HiBitSoftware.StartUpManager",
      "name": "HiBit Startup Manager",
      "manager": "winget",
      "source": "winget",
      "group": "System & Hardware",
      "tags": [
        "startup",
        "boot",
        "optimization"
      ]
    },
    {
      "id": "Henry++.MemReduct",
      "name": "Mem Reduct",
      "manager": "winget",
      "source": "winget",
      "group": "System & Hardware",
      "tags": [
        "ram",
        "memory",
        "cleaner"
      ]
    },
    {
      "id": "zhongyang219.TrafficMonitor.Lite",
      "name": "TrafficMonitor (Lite)",
      "manager": "winget",
      "source": "winget",
      "group": "System & Hardware",
      "tags": [
        "monitor",
        "network",
        "taskbar"
      ]
    },
    {
      "id": "REALiX.HWiNFO",
      "name": "HWiNFO",
      "manager": "winget",
      "source": "winget",
      "group": "System & Hardware",
      "tags": [
        "sensors",
        "hardware",
        "diagnostics"
      ]
    },
    {
      "id": "FinalWire.AIDA64.Extreme",
      "name": "AIDA64 Extreme",
      "manager": "winget",
      "source": "winget",
      "group": "System & Hardware",
      "tags": [
        "benchmark",
        "hardware",
        "diagnostics",
        "paid"
      ],
      "paid": true
    },
    {
      "id": "CPUID.CPU-Z",
      "name": "CPUID CPU-Z",
      "manager": "winget",
      "source": "winget",
      "group": "System & Hardware",
      "tags": [
        "cpu",
        "specs",
        "hardware"
      ]
    },
    {
      "id": "TechPowerUp.GPU-Z",
      "name": "TechPowerUp GPU-Z",
      "manager": "winget",
      "source": "winget",
      "group": "System & Hardware",
      "tags": [
        "gpu",
        "specs",
        "hardware"
      ]
    },
    {
      "id": "CrystalDewWorld.CrystalDiskInfo",
      "name": "CrystalDiskInfo",
      "manager": "winget",
      "source": "winget",
      "group": "System & Hardware",
      "tags": [
        "ssd",
        "smart",
        "health"
      ]
    },
    {
      "id": "CrystalDewWorld.CrystalDiskMark",
      "name": "CrystalDiskMark",
      "manager": "winget",
      "source": "winget",
      "group": "System & Hardware",
      "tags": [
        "ssd",
        "benchmark",
        "speed"
      ]
    },
    {
      "id": "OCBase.OCCT.Personal",
      "name": "OCCT",
      "manager": "winget",
      "source": "winget",
      "group": "System & Hardware",
      "tags": [
        "stress-test",
        "stability",
        "hardware"
      ]
    },
    {
      "id": "Rem0o.FanControl",
      "name": "FanControl",
      "manager": "winget",
      "source": "winget",
      "group": "System & Hardware",
      "tags": [
        "cooling",
        "fans",
        "temperature"
      ]
    },
    {
      "id": "Oracle.VirtualBox",
      "name": "Oracle VM VirtualBox",
      "manager": "winget",
      "source": "winget",
      "group": "System & Hardware",
      "tags": [
        "vm",
        "virtualization",
        "hypervisor"
      ]
    },
    {
      "id": "Microsoft.AppInstaller",
      "name": "App Installer",
      "manager": "winget",
      "source": "winget",
      "group": "System & Hardware",
      "tags": [
        "winget",
        "msix",
        "package-manager"
      ]
    },
    {
      "id": "Devolutions.UniGetUI",
      "name": "UniGetUI",
      "manager": "winget",
      "source": "winget",
      "group": "System & Hardware",
      "tags": [
        "package-manager",
        "winget",
        "utility"
      ]
    },
    {
      "id": "CrystalIDEASoftware.UninstallTool",
      "name": "Uninstall Tool",
      "manager": "winget",
      "source": "winget",
      "group": "System & Hardware",
      "tags": [
        "uninstaller",
        "cleanup",
        "utility",
        "paid"
      ],
      "paid": true
    },
    {
      "id": "Microsoft.Sysinternals.Autoruns",
      "name": "Autoruns",
      "manager": "winget",
      "source": "winget",
      "group": "System & Hardware",
      "tags": [
        "startup",
        "sysinternals",
        "diagnostics"
      ]
    },
    {
      "id": "Microsoft.Sysinternals.ProcessMonitor",
      "name": "Process Monitor",
      "manager": "winget",
      "source": "winget",
      "group": "System & Hardware",
      "tags": [
        "monitoring",
        "sysinternals",
        "debugging"
      ]
    },
    {
      "id": "Microsoft.Sysinternals.PsTools",
      "name": "PsTools",
      "manager": "winget",
      "source": "winget",
      "group": "System & Hardware",
      "tags": [
        "sysinternals",
        "cli",
        "admin"
      ]
    },
    {
      "id": "Microsoft.SecurityComplianceToolkit.LGPO",
      "name": "LGPO",
      "manager": "winget",
      "source": "winget",
      "group": "System & Hardware",
      "tags": [
        "group-policy",
        "cli",
        "admin"
      ],
      "note": "Command-line tool for Local Group Policy, used by the Group Policy page"
    },
    {
      "id": "CodingWondersSoftware.DISMTools.Stable",
      "name": "DISMTools",
      "manager": "winget",
      "source": "winget",
      "group": "System & Hardware",
      "tags": [
        "dism",
        "windows-image",
        "deployment"
      ]
    },
    {
      "id": "Nlitesoft.NTLite",
      "name": "NTLite",
      "manager": "winget",
      "source": "winget",
      "group": "System & Hardware",
      "tags": [
        "windows-image",
        "deployment",
        "customize"
      ],
      "note": "Free for personal use; paid licenses unlock more features"
    },
    {
      "id": "9PGZKJC81Q7J",
      "name": "Cinebench",
      "manager": "winget",
      "source": "msstore",
      "group": "System & Hardware",
      "tags": [
        "benchmark",
        "cpu",
        "maxon"
      ],
      "note": "Current Cinebench release (2024 or later) from the Microsoft Store"
    },
    {
      "id": "Guru3D.Afterburner",
      "name": "MSI Afterburner",
      "manager": "winget",
      "source": "winget",
      "group": "System & Hardware",
      "tags": [
        "gpu",
        "overclocking",
        "monitoring"
      ]
    },
    {
      "id": "Valve.Steam",
      "name": "Steam",
      "manager": "winget",
      "source": "winget",
      "group": "Gaming & Emulation",
      "tags": [
        "games",
        "store",
        "launcher"
      ]
    },
    {
      "id": "EpicGames.EpicGamesLauncher",
      "name": "Epic Games Launcher",
      "manager": "winget",
      "source": "winget",
      "group": "Gaming & Emulation",
      "tags": [
        "games",
        "store",
        "launcher"
      ]
    },
    {
      "id": "GOG.Galaxy",
      "name": "GOG GALAXY",
      "manager": "winget",
      "source": "winget",
      "group": "Gaming & Emulation",
      "tags": [
        "games",
        "drm-free",
        "launcher"
      ]
    },
    {
      "id": "Blizzard.BattleNet",
      "name": "Battle.net Setup",
      "manager": "winget",
      "source": "winget",
      "group": "Gaming & Emulation",
      "tags": [
        "games",
        "blizzard",
        "launcher"
      ]
    },
    {
      "id": "ElectronicArts.EADesktop",
      "name": "EA app",
      "manager": "winget",
      "source": "winget",
      "group": "Gaming & Emulation",
      "tags": [
        "games",
        "ea",
        "launcher"
      ],
      "note": "Replaces Origin"
    },
    {
      "id": "Ubisoft.Connect",
      "name": "Ubisoft Connect",
      "manager": "winget",
      "source": "winget",
      "group": "Gaming & Emulation",
      "tags": [
        "games",
        "ubisoft",
        "launcher"
      ]
    },
    {
      "id": "Mojang.MinecraftLauncher",
      "name": "Minecraft Launcher",
      "manager": "winget",
      "source": "winget",
      "group": "Gaming & Emulation",
      "tags": [
        "games",
        "minecraft",
        "sandbox"
      ]
    },
    {
      "id": "Google.PlayGames",
      "name": "Google Play Games",
      "manager": "winget",
      "source": "winget",
      "group": "Gaming & Emulation",
      "tags": [
        "games",
        "android",
        "pc"
      ]
    },
    {
      "id": "Libretro.RetroArch",
      "name": "RetroArch",
      "manager": "winget",
      "source": "winget",
      "group": "Gaming & Emulation",
      "tags": [
        "emulator",
        "retro",
        "console"
      ]
    },
    {
      "id": "PPSSPPTeam.PPSSPP",
      "name": "PPSSPP",
      "manager": "winget",
      "source": "winget",
      "group": "Gaming & Emulation",
      "tags": [
        "emulator",
        "psp",
        "console"
      ]
    },
    {
      "id": "ItchIo.Itch",
      "name": "itch",
      "manager": "winget",
      "source": "winget",
      "group": "Gaming & Emulation",
      "tags": [
        "games",
        "indie",
        "launcher"
      ]
    },
    {
      "id": "RockstarGames.Launcher",
      "name": "Rockstar Games Launcher",
      "manager": "winget",
      "source": "winget",
      "group": "Gaming & Emulation",
      "tags": [
        "games",
        "rockstar",
        "launcher"
      ]
    },
    {
      "id": "Bethesda.Launcher",
      "name": "Bethesda.net Launcher",
      "manager": "winget",
      "source": "winget",
      "group": "Gaming & Emulation",
      "tags": [
        "games",
        "bethesda",
        "launcher",
        "legacy"
      ],
      "note": "Bethesda retired this launcher in 2022 and moved its games to Steam"
    },
    {
      "id": "Cemu.Cemu",
      "name": "Cemu",
      "manager": "winget",
      "source": "winget",
      "group": "Gaming & Emulation",
      "tags": [
        "emulator",
        "wii-u",
        "nintendo"
      ]
    },
    {
      "id": "Overwolf.CurseForge",
      "name": "CurseForge",
      "manager": "winget",
      "source": "winget",
      "group": "Gaming & Emulation",
      "tags": [
        "mods",
        "minecraft",
        "launcher"
      ]
    },
    {
      "id": "Nvidia.GeForceNow",
      "name": "GeForce NOW",
      "manager": "winget",
      "source": "winget",
      "group": "Gaming & Emulation",
      "tags": [
        "cloud-gaming",
        "nvidia",
        "streaming"
      ]
    },
    {
      "id": "Modrinth.ModrinthApp",
      "name": "Modrinth App",
      "manager": "winget",
      "source": "winget",
      "group": "Gaming & Emulation",
      "tags": [
        "mods",
        "minecraft",
        "launcher"
      ]
    },
    {
      "id": "abbodi1406.vcredist",
      "name": "Visual C++ Redistributable AIO",
      "manager": "winget",
      "source": "winget",
      "group": "Runtimes & Libraries",
      "tags": [
        "vcredist",
        "aio",
        "runtime"
      ]
    },
    {
      "id": "Microsoft.VCRedist.2015+.x64",
      "name": "Microsoft Visual C++ v14 Redistributable (x64)",
      "manager": "winget",
      "source": "winget",
      "group": "Runtimes & Libraries",
      "tags": [
        "vcredist",
        "x64",
        "runtime"
      ]
    },
    {
      "id": "Microsoft.VCRedist.2015+.x86",
      "name": "Microsoft Visual C++ v14 Redistributable (x86)",
      "manager": "winget",
      "source": "winget",
      "group": "Runtimes & Libraries",
      "tags": [
        "vcredist",
        "x86",
        "runtime"
      ]
    },
    {
      "id": "Microsoft.VCRedist.2013.x64",
      "name": "Microsoft Visual C++ 2013 Redistributable (x64)",
      "manager": "winget",
      "source": "winget",
      "group": "Runtimes & Libraries",
      "tags": [
        "vcredist",
        "x64",
        "runtime",
        "legacy"
      ],
      "note": "Vendor support has ended; install only for older apps that need it"
    },
    {
      "id": "Microsoft.VCRedist.2013.x86",
      "name": "Microsoft Visual C++ 2013 Redistributable (x86)",
      "manager": "winget",
      "source": "winget",
      "group": "Runtimes & Libraries",
      "tags": [
        "vcredist",
        "x86",
        "runtime",
        "legacy"
      ],
      "note": "Vendor support has ended; install only for older apps that need it"
    },
    {
      "id": "Microsoft.VCRedist.2012.x64",
      "name": "Microsoft Visual C++ 2012 Redistributable (x64)",
      "manager": "winget",
      "source": "winget",
      "group": "Runtimes & Libraries",
      "tags": [
        "vcredist",
        "x64",
        "runtime",
        "legacy"
      ],
      "note": "Vendor support has ended; install only for older apps that need it"
    },
    {
      "id": "Microsoft.VCRedist.2012.x86",
      "name": "Microsoft Visual C++ 2012 Redistributable (x86)",
      "manager": "winget",
      "source": "winget",
      "group": "Runtimes & Libraries",
      "tags": [
        "vcredist",
        "x86",
        "runtime",
        "legacy"
      ],
      "note": "Vendor support has ended; install only for older apps that need it"
    },
    {
      "id": "Microsoft.VCRedist.2010.x64",
      "name": "Microsoft Visual C++ 2010 x64 Redistributable",
      "manager": "winget",
      "source": "winget",
      "group": "Runtimes & Libraries",
      "tags": [
        "vcredist",
        "x64",
        "runtime",
        "legacy"
      ],
      "note": "Vendor support has ended; install only for older apps that need it"
    },
    {
      "id": "Microsoft.VCRedist.2010.x86",
      "name": "Microsoft Visual C++ 2010 x86 Redistributable",
      "manager": "winget",
      "source": "winget",
      "group": "Runtimes & Libraries",
      "tags": [
        "vcredist",
        "x86",
        "runtime",
        "legacy"
      ],
      "note": "Vendor support has ended; install only for older apps that need it"
    },
    {
      "id": "Microsoft.VCRedist.2008.x64",
      "name": "Microsoft Visual C++ 2008 Redistributable - x64",
      "manager": "winget",
      "source": "winget",
      "group": "Runtimes & Libraries",
      "tags": [
        "vcredist",
        "x64",
        "runtime",
        "legacy"
      ],
      "note": "Vendor support has ended; install only for older apps that need it"
    },
    {
      "id": "Microsoft.VCRedist.2008.x86",
      "name": "Microsoft Visual C++ 2008 Redistributable - x86",
      "manager": "winget",
      "source": "winget",
      "group": "Runtimes & Libraries",
      "tags": [
        "vcredist",
        "x86",
        "runtime",
        "legacy"
      ],
      "note": "Vendor support has ended; install only for older apps that need it"
    },
    {
      "id": "Microsoft.VCRedist.2005.x64",
      "name": "Microsoft Visual C++ 2005 Redistributable (x64)",
      "manager": "winget",
      "source": "winget",
      "group": "Runtimes & Libraries",
      "tags": [
        "vcredist",
        "x64",
        "runtime",
        "legacy"
      ],
      "note": "Vendor support has ended; install only for older apps that need it"
    },
    {
      "id": "Microsoft.VCRedist.2005.x86",
      "name": "Microsoft Visual C++ 2005 Redistributable",
      "manager": "winget",
      "source": "winget",
      "group": "Runtimes & Libraries",
      "tags": [
        "vcredist",
        "x86",
        "runtime",
        "legacy"
      ],
      "note": "Vendor support has ended; install only for older apps that need it"
    },
    {
      "id": "Microsoft.VCLibs.Desktop.14",
      "name": "Microsoft Visual C++ 2015 UWP Desktop Runtime Package",
      "manager": "winget",
      "source": "winget",
      "group": "Runtimes & Libraries",
      "tags": [
        "uwp",
        "runtime",
        "windows"
      ]
    },
    {
      "id": "Microsoft.VSTOR",
      "name": "Microsoft Visual Studio 2010 Tools for Office Runtime",
      "manager": "winget",
      "source": "winget",
      "group": "Runtimes & Libraries",
      "tags": [
        "office",
        "vsto",
        "runtime",
        "legacy"
      ],
      "note": "Vendor support has ended; install only for older apps that need it"
    },
    {
      "id": "Microsoft.DotNet.DesktopRuntime.10",
      "name": "Microsoft .NET Windows Desktop Runtime 10.0",
      "manager": "winget",
      "source": "winget",
      "group": "Runtimes & Libraries",
      "tags": [
        "dotnet",
        "desktop",
        "runtime",
        "lts"
      ]
    },
    {
      "id": "Microsoft.DotNet.DesktopRuntime.9",
      "name": "Microsoft .NET Windows Desktop Runtime 9.0",
      "manager": "winget",
      "source": "winget",
      "group": "Runtimes & Libraries",
      "tags": [
        "dotnet",
        "desktop",
        "runtime",
        "legacy"
      ],
      "note": ".NET 9 is out of support; keep only for apps that still need it"
    },
    {
      "id": "Microsoft.DotNet.DesktopRuntime.8",
      "name": "Microsoft .NET Windows Desktop Runtime 8.0",
      "manager": "winget",
      "source": "winget",
      "group": "Runtimes & Libraries",
      "tags": [
        "dotnet",
        "desktop",
        "runtime",
        "legacy"
      ],
      "note": ".NET 8 support ended 2026-11-10; keep only for apps that still need it"
    },
    {
      "id": "Microsoft.DotNet.Runtime.10",
      "name": "Microsoft .NET Runtime 10.0",
      "manager": "winget",
      "source": "winget",
      "group": "Runtimes & Libraries",
      "tags": [
        "dotnet",
        "cli",
        "runtime",
        "lts"
      ]
    },
    {
      "id": "Microsoft.DotNet.Runtime.9",
      "name": "Microsoft .NET Runtime 9.0",
      "manager": "winget",
      "source": "winget",
      "group": "Runtimes & Libraries",
      "tags": [
        "dotnet",
        "cli",
        "runtime",
        "legacy"
      ],
      "note": ".NET 9 is out of support; keep only for apps that still need it"
    },
    {
      "id": "Microsoft.DotNet.Runtime.8",
      "name": "Microsoft .NET Runtime 8.0",
      "manager": "winget",
      "source": "winget",
      "group": "Runtimes & Libraries",
      "tags": [
        "dotnet",
        "cli",
        "runtime",
        "legacy"
      ],
      "note": ".NET 8 support ended 2026-11-10; keep only for apps that still need it"
    },
    {
      "id": "Oracle.JavaRuntimeEnvironment",
      "name": "Java 8",
      "manager": "winget",
      "source": "winget",
      "group": "Runtimes & Libraries",
      "tags": [
        "java",
        "jre",
        "runtime",
        "legacy"
      ],
      "note": "Vendor support has ended; install only for older apps that need it"
    },
    {
      "id": "Microsoft.XNARedist",
      "name": "Microsoft XNA Framework Redistributable Refresh",
      "manager": "winget",
      "source": "winget",
      "group": "Runtimes & Libraries",
      "tags": [
        "xna",
        "gaming",
        "runtime",
        "legacy"
      ],
      "note": "Vendor support has ended; install only for older apps that need it"
    },
    {
      "id": "Microsoft.DotNet.Runtime.11",
      "name": "Microsoft .NET Runtime 11.0",
      "manager": "winget",
      "source": "winget",
      "group": "Runtimes & Libraries",
      "tags": [
        "dotnet",
        "cli",
        "runtime",
        "sts"
      ]
    },
    {
      "id": "Microsoft.DotNet.DesktopRuntime.7",
      "name": "Microsoft .NET Windows Desktop Runtime 7.0",
      "manager": "winget",
      "source": "winget",
      "group": "Runtimes & Libraries",
      "tags": [
        "dotnet",
        "desktop",
        "runtime",
        "legacy"
      ],
      "note": ".NET 7 support ended May 2024; install only for apps that still need it"
    },
    {
      "id": "Microsoft.DotNet.Runtime.7",
      "name": "Microsoft .NET Runtime 7.0",
      "manager": "winget",
      "source": "winget",
      "group": "Runtimes & Libraries",
      "tags": [
        "dotnet",
        "cli",
        "runtime",
        "legacy"
      ],
      "note": ".NET 7 support ended May 2024; install only for apps that still need it"
    },
    {
      "id": "Microsoft.DotNet.DesktopRuntime.6",
      "name": "Microsoft .NET Windows Desktop Runtime 6.0",
      "manager": "winget",
      "source": "winget",
      "group": "Runtimes & Libraries",
      "tags": [
        "dotnet",
        "desktop",
        "runtime",
        "legacy"
      ],
      "note": ".NET 6 support ended Nov 2024; install only for apps that still need it"
    },
    {
      "id": "Microsoft.DotNet.Runtime.6",
      "name": "Microsoft .NET Runtime 6.0",
      "manager": "winget",
      "source": "winget",
      "group": "Runtimes & Libraries",
      "tags": [
        "dotnet",
        "cli",
        "runtime",
        "legacy"
      ],
      "note": ".NET 6 support ended Nov 2024; install only for apps that still need it"
    },
    {
      "id": "Microsoft.DotNet.DesktopRuntime.5",
      "name": "Microsoft .NET Windows Desktop Runtime 5.0",
      "manager": "winget",
      "source": "winget",
      "group": "Runtimes & Libraries",
      "tags": [
        "dotnet",
        "desktop",
        "runtime",
        "legacy"
      ],
      "note": ".NET 5 support ended May 2022; install only for apps that still need it"
    },
    {
      "id": "Microsoft.DotNet.Runtime.5",
      "name": "Microsoft .NET Runtime 5.0",
      "manager": "winget",
      "source": "winget",
      "group": "Runtimes & Libraries",
      "tags": [
        "dotnet",
        "cli",
        "runtime",
        "legacy"
      ],
      "note": ".NET 5 support ended May 2022; install only for apps that still need it"
    },
    {
      "id": "Microsoft.DotNet.DesktopRuntime.3_1",
      "name": "Microsoft .NET Windows Desktop Runtime 3.1",
      "manager": "winget",
      "source": "winget",
      "group": "Runtimes & Libraries",
      "tags": [
        "dotnet",
        "desktop",
        "runtime",
        "legacy"
      ],
      "note": ".NET Core 3.1 support ended Dec 2022; install only for apps that still need it"
    },
    {
      "id": "Microsoft.DotNet.Runtime.3_1",
      "name": "Microsoft .NET Runtime 3.1",
      "manager": "winget",
      "source": "winget",
      "group": "Runtimes & Libraries",
      "tags": [
        "dotnet",
        "cli",
        "runtime",
        "legacy"
      ],
      "note": ".NET Core 3.1 support ended Dec 2022; install only for apps that still need it"
    },
    {
      "id": "Microsoft.DotNet.SDK.3_1",
      "name": "Microsoft .NET SDK 3.1",
      "manager": "winget",
      "source": "winget",
      "group": "Runtimes & Libraries",
      "tags": [
        "dotnet",
        "sdk",
        "dev",
        "legacy"
      ],
      "note": ".NET Core 3.1 support ended Dec 2022; install only for projects that still need it"
    }
  ],
  "presets": [
    {
      "key": "FreshWindows",
      "label": "Fresh Windows Setup",
      "ids": [
        "Google.Chrome",
        "7zip.7zip",
        "Bitwarden.Bitwarden",
        "Microsoft.PowerToys",
        "UniKey.UniKey",
        "VideoLAN.VLC",
        "SumatraPDF.SumatraPDF",
        "abbodi1406.vcredist"
      ]
    },
    {
      "key": "DevWorkstation",
      "label": "Developer Setup",
      "ids": [
        "Microsoft.VisualStudioCode",
        "Git.Git",
        "GitHub.GitHubDesktop",
        "Microsoft.WindowsTerminal",
        "Docker.DockerDesktop",
        "Microsoft.WSL",
        "OpenJS.NodeJS.LTS",
        "astral-sh.uv",
        "Anthropic.ClaudeCode",
        "DBBrowserForSQLite.DBBrowserForSQLite"
      ]
    }
  ]
}
'@

function Get-SelectedCatalog {
    if ([string]::IsNullOrWhiteSpace($CatalogPath)) { return Read-AppCatalog -Json $EmbeddedCatalogJson }
    return Read-AppCatalog -Path $CatalogPath
}
$CatalogLabel = if ([string]::IsNullOrWhiteSpace($CatalogPath)) { "built in (v$ScriptVersion)" } else { $CatalogPath }

# ==============================================================================
# CONSOLE MODE: -ValidateCatalog
# ==============================================================================
if ($ValidateCatalog) {
    $catalog = Get-SelectedCatalog
    $issues = New-Object System.Collections.Generic.List[string]
    foreach ($p in $catalog.Problems) { $issues.Add("catalog: $p") }

    $wingetPath = Get-WingetPath
    if (-not $wingetPath) {
        Write-Host "winget is not installed, so package IDs cannot be checked." -ForegroundColor Red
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
            Write-Host ("  NOT FOUND (exit 0x{0:X8})" -f $code) -ForegroundColor Red
            $issues.Add(("{0} ({1}): winget show failed with 0x{2:X8}" -f $app.Id, $app.Source, $code))
        }
    }
    Write-Host "pip, choco and scoop entries are not checked." -ForegroundColor Gray

    Write-Host ""
    if ($issues.Count -eq 0) { Write-Host "Catalog OK ($CatalogLabel): $($catalog.Apps.Count) apps." -ForegroundColor Green }
    else {
        Write-Host "$($issues.Count) problem(s):" -ForegroundColor Red
        $issues | ForEach-Object { Write-Host "  - $_" }
    }
    # No "exit" here: under irm | iex it would close the PowerShell window
    $global:LASTEXITCODE = $issues.Count
    return
}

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
# ==============================================================================
# ViewModel.ps1 - row objects for the DataGrid, and the state of each group header
# AppItem raises PropertyChanged, so the grid updates by itself.
# The class name carries the version: a PowerShell session cannot reload a changed type.
# ==============================================================================

if (-not ('BatchInstallerV22.AppItem' -as [type])) {
    Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.ComponentModel;

namespace BatchInstallerV22
{
    // Header state of one group in the app list. There is one object per group name, and
    // every AppItem of that group points to it, so the header can bind to Items[0].GroupState
    // and the open/closed state survives the view refresh that rebuilds the group headers.
    public class AppGroup : INotifyPropertyChanged
    {
        private static readonly Dictionary<string, AppGroup> All = new Dictionary<string, AppGroup>(StringComparer.OrdinalIgnoreCase);

        public static AppGroup For(string name)
        {
            string key = name ?? "";
            AppGroup g;
            if (!All.TryGetValue(key, out g)) { g = new AppGroup(key); All[key] = g; }
            return g;
        }

        public static void SetAllExpanded(bool expanded)
        {
            foreach (AppGroup g in All.Values) { g.IsExpanded = expanded; }
        }

        public event PropertyChangedEventHandler PropertyChanged;

        private void Raise(string propertyName)
        {
            PropertyChangedEventHandler handler = PropertyChanged;
            if (handler != null) { handler(this, new PropertyChangedEventArgs(propertyName)); }
        }

        private AppGroup(string name) { Name = name; }

        public string Name { get; private set; }

        private bool _isExpanded = true;
        public bool IsExpanded
        {
            get { return _isExpanded; }
            set { if (_isExpanded != value) { _isExpanded = value; Raise("IsExpanded"); } }
        }

        private int _tickedCount;
        public int TickedCount { get { return _tickedCount; } }
        public string TickedText { get { return _tickedCount > 0 ? _tickedCount + " ticked" : ""; } }

        // Bound two-way to the header box. A click stores the toggled value here, then
        // SetCounts puts back the real state (true = all shown ticked, null = some).
        private bool? _tickState = false;
        public bool? TickState
        {
            get { return _tickState; }
            set { _tickState = value; }
        }

        public void SetCounts(int shown, int ticked)
        {
            bool? state = ticked <= 0 ? (bool?)false : (ticked >= shown ? (bool?)true : null);
            if (_tickedCount != ticked) { _tickedCount = ticked; Raise("TickedCount"); Raise("TickedText"); }
            if (_tickState != state) { _tickState = state; Raise("TickState"); }
        }
    }

    public class AppItem : INotifyPropertyChanged
    {
        public event PropertyChangedEventHandler PropertyChanged;

        private void Raise(string propertyName)
        {
            PropertyChangedEventHandler handler = PropertyChanged;
            if (handler != null) { handler(this, new PropertyChangedEventArgs(propertyName)); }
        }

        public string Id { get; set; }
        public string Name { get; set; }
        public string Manager { get; set; }
        public string Source { get; set; }
        private string _group = "";
        public string Group
        {
            get { return _group; }
            set { _group = value ?? ""; GroupState = AppGroup.For(_group); }
        }
        public AppGroup GroupState { get; private set; }
        public string PinVersion { get; set; }
        public bool IsPaid { get; set; }
        public string Note { get; set; }

        // Short name of the package manager, for the Source column and filter
        public string ManagerLabel
        {
            get
            {
                string m = (Manager ?? "").ToLowerInvariant();
                if (m == "pip") { return "pip"; }
                if (m == "choco" || m == "chocolatey") { return "Chocolatey"; }
                if (m == "scoop") { return "Scoop"; }
                if ((Source ?? "").ToLowerInvariant() == "msstore") { return "Microsoft Store"; }
                return "winget";
            }
        }

        private string[] _tags = new string[0];
        public string[] Tags
        {
            get { return _tags; }
            set { _tags = value ?? new string[0]; Raise("Tags"); Raise("TagsDisplay"); Raise("IsLegacy"); }
        }
        public string TagsDisplay { get { return string.Join(", ", _tags); } }
        public bool IsLegacy
        {
            get
            {
                foreach (string t in _tags) { if (string.Equals(t, "legacy", StringComparison.OrdinalIgnoreCase)) { return true; } }
                return false;
            }
        }

        private bool _isSelected;
        public bool IsSelected
        {
            get { return _isSelected; }
            set { if (_isSelected != value) { _isSelected = value; Raise("IsSelected"); } }
        }

        private string _installStatus = "Checking...";
        public string InstallStatus
        {
            get { return _installStatus; }
            set { if (_installStatus != value) { _installStatus = value; Raise("InstallStatus"); Raise("StatusBackground"); } }
        }

        // Pill colour behind the status text
        public string StatusBackground
        {
            get
            {
                if (_installStatus == "Installed") { return "#DCFCE7"; }
                if (_installStatus == "Unknown") { return "#FEF3C7"; }
                return "#F3F4F6";
            }
        }

        private string _statusColor = "#6B7280";
        public string StatusColor
        {
            get { return _statusColor; }
            set { if (_statusColor != value) { _statusColor = value; Raise("StatusColor"); } }
        }

        private string _installedVersion = "";
        public string InstalledVersion
        {
            get { return _installedVersion; }
            set { if (_installedVersion != value) { _installedVersion = value; Raise("InstalledVersion"); } }
        }
    }
}
'@
}

function Get-AutoGroup {
    # Guess a group for apps that are not in the catalog (for example from an imported JSON)
    param([string]$Probe)
    switch -Regex ($Probe.ToLowerInvariant()) {
        "claude|anthropic|perplexity|openai|chatgpt|copilot|ollama" { return "AI & Assistants" }
        "chrome|firefox|brave|edge|opera|vivaldi|browser|adguard" { return "Browsers & Web" }
        "discord|telegram|zalo|teams|slack|zoom|thunderbird|mail|tutanota" { return "Communication & Social" }
        "code|studio|git|docker|wsl|terminal|node|python|uv|sql|postgres|postman|fiddler|dev|pip|antigravity" { return "Development & IDEs" }
        "bitwarden|keepass|protonpass|cryptomator|veracrypt|auth|portmaster|vpn" { return "Security & Privacy" }
        "tailscale|netbird|wireguard|dns|scanner|rustdesk|parsec|ultraviewer|torrent|download" { return "Networking & Remote Access" }
        "vlc|codec|music|audio|spotify|audacity|obs|kdenlive|ffmpeg|handbrake|blender|gimp|inkscape|photo|image|video" { return "Multimedia & Graphics" }
        "office|libreoffice|obsidian|pandoc|typst|pdf|calibre|kindle|ebook" { return "Office & Documents" }
        "powertoys|autohotkey|espanso|ditto|everything|listary|files|unikey|bionic" { return "Productivity & Desktop" }
        "7zip|winrar|backup|rclone|onedrive|drive|treesize|partition|ventoy|burn" { return "Storage & Backup" }
        "sysinternals|uninstall|startup|mem|hwinfo|aida64|cpu-z|gpu-z|crystaldisk|occt|fancontrol|virtualbox" { return "System & Hardware" }
        "steam|epic|gog|battle|ubisoft|minecraft|game|retroarch|ppsspp|eadesktop" { return "Gaming & Emulation" }
        "vcredist|dotnet|runtime|redist|java|xna|vclibs" { return "Runtimes & Libraries" }
    }
    return "Imported / Uncategorized"
}

function New-AppViewModel {
    <#
    .SYNOPSIS
    Create an AppItem. Missing details are taken from the catalog when the ID is known.
    #>
    param(
        [Parameter(Mandatory)][string]$Id,
        [string]$Name,
        [string]$Manager = "winget",
        [string]$Source = "winget",
        [string]$Group = "",
        [string[]]$Tags = @(),
        [bool]$IsPaid = $false,
        [string]$Note = "",
        [string]$PinVersion = "",
        [bool]$IsSelected = $false,
        [hashtable]$Lookup = @{}
    )

    $key = $Id.ToLowerInvariant()
    if ($Lookup.ContainsKey($key)) {
        $known = $Lookup[$key]
        if ([string]::IsNullOrWhiteSpace($Group)) { $Group = $known.Group }
        if ($Tags.Count -eq 0) { $Tags = $known.Tags }
        if ([string]::IsNullOrWhiteSpace($Name)) { $Name = $known.Name }
        if (-not $IsPaid) { $IsPaid = $known.IsPaid }
        if ([string]::IsNullOrWhiteSpace($Note)) { $Note = $known.Note }
        if ([string]::IsNullOrWhiteSpace($PinVersion)) { $PinVersion = $known.PinVersion }
    }
    else {
        if ([string]::IsNullOrWhiteSpace($Group)) { $Group = Get-AutoGroup -Probe "$Id $Name" }
        if ($Tags.Count -eq 0) {
            $autoTags = @("imported")
            if (-not [string]::IsNullOrWhiteSpace($Source)) { $autoTags += $Source.ToLowerInvariant() }
            if (-not [string]::IsNullOrWhiteSpace($Manager) -and $Manager.ToLowerInvariant() -ne $Source.ToLowerInvariant()) { $autoTags += $Manager.ToLowerInvariant() }
            $Tags = $autoTags
        }
    }
    if ([string]::IsNullOrWhiteSpace($Name)) { $Name = $Id }

    $item = New-Object BatchInstallerV22.AppItem
    $item.Id         = $Id
    $item.Name       = $Name
    $item.Manager    = $Manager.ToLowerInvariant()
    $item.Source     = $Source.ToLowerInvariant()
    $item.Group      = $Group
    $item.Tags       = [string[]]$Tags
    $item.IsPaid     = $IsPaid
    $item.Note       = $(if ([string]::IsNullOrWhiteSpace($Note)) { $null } else { $Note })
    $item.PinVersion = $PinVersion
    $item.IsSelected = $IsSelected
    return $item
}

function Show-Message {
    param(
        [string]$Text,
        [string]$Title = $ScriptName,
        [System.Windows.MessageBoxButton]$Buttons = [System.Windows.MessageBoxButton]::OK,
        [System.Windows.MessageBoxImage]$Icon = [System.Windows.MessageBoxImage]::Information
    )
    return [System.Windows.MessageBox]::Show($Text, $Title, $Buttons, $Icon)
}


# --- Load the catalog ---------------------------------------------------------
try {
    $Catalog = Get-SelectedCatalog
}
catch {
    Show-Message -Text "Could not load the app catalog:`n$($_.Exception.Message)`n`nCatalog: $CatalogLabel" -Title "Catalog Error" -Icon Error | Out-Null
    return
}
$PresetProfiles = $Catalog.Presets

$CatalogLookup = @{}
foreach ($entry in $Catalog.Apps) { $CatalogLookup[$entry.Id.ToLowerInvariant()] = $entry }

# --- Rows ---------------------------------------------------------------------
$Apps = New-Object 'System.Collections.ObjectModel.ObservableCollection[BatchInstallerV22.AppItem]'
foreach ($entry in $Catalog.Apps) {
    $Apps.Add((New-AppViewModel -Id $entry.Id -Name $entry.Name -Manager $entry.Manager -Source $entry.Source `
        -Group $entry.Group -Tags $entry.Tags -IsPaid $entry.IsPaid -Note $entry.Note -PinVersion $entry.PinVersion -Lookup $CatalogLookup))
}

$IsElevated = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

# ==============================================================================
# WPF XAML
# ==============================================================================
[xml]$XAML = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="$ScriptName v$ScriptVersion" Height="800" Width="1280" MinHeight="600" MinWidth="1060"
        WindowStartupLocation="CenterScreen" Background="#F3F4F6" FontFamily="Segoe UI" FontSize="13"
        TextOptions.TextFormattingMode="Display" UseLayoutRounding="True">
    <Window.Resources>
        <BooleanToVisibilityConverter x:Key="BoolToVis"/>

        <!-- Buttons: rounded, flat, with hover / pressed / disabled states -->
        <Style x:Key="Btn" TargetType="Button">
            <Setter Property="Background" Value="White"/>
            <Setter Property="Foreground" Value="#1F2937"/>
            <Setter Property="BorderBrush" Value="#D1D5DB"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Padding" Value="14,0"/>
            <Setter Property="Height" Value="34"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="Bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                                BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="6" Padding="{TemplateBinding Padding}" SnapsToDevicePixels="True">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="BorderBrush" Value="#60A5FA"/></Trigger>
                            <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="Bd" Property="BorderBrush" Value="#2563EB"/></Trigger>
                            <Trigger Property="IsPressed" Value="True"><Setter TargetName="Bd" Property="Opacity" Value="0.8"/></Trigger>
                            <Trigger Property="IsEnabled" Value="False"><Setter TargetName="Bd" Property="Opacity" Value="0.45"/></Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style x:Key="BtnPrimary" TargetType="Button" BasedOn="{StaticResource Btn}">
            <Setter Property="Background" Value="#2563EB"/>
            <Setter Property="Foreground" Value="White"/>
            <Setter Property="BorderBrush" Value="#2563EB"/>
            <Setter Property="FontWeight" Value="Bold"/>
        </Style>
        <Style x:Key="BtnSmall" TargetType="Button" BasedOn="{StaticResource Btn}">
            <Setter Property="Height" Value="26"/>
            <Setter Property="Padding" Value="10,0"/>
            <Setter Property="FontSize" Value="12"/>
        </Style>
        <Style x:Key="BtnChip" TargetType="Button" BasedOn="{StaticResource BtnSmall}">
            <Setter Property="Foreground" Value="#1E3A8A"/>
            <Setter Property="BorderBrush" Value="#93C5FD"/>
            <Setter Property="Margin" Value="0,0,8,0"/>
        </Style>

        <!-- Small text button, used in the App column header -->
        <Style x:Key="BtnLink" TargetType="Button">
            <Setter Property="Foreground" Value="#2563EB"/>
            <Setter Property="FontSize" Value="12"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="Bd" Background="Transparent" BorderBrush="Transparent" BorderThickness="1" CornerRadius="4" Padding="6,1">
                            <ContentPresenter VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="Background" Value="#DBEAFE"/></Trigger>
                            <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="Bd" Property="BorderBrush" Value="#2563EB"/></Trigger>
                            <Trigger Property="IsPressed" Value="True"><Setter TargetName="Bd" Property="Opacity" Value="0.8"/></Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <!-- Group header in the app list: the whole bar opens or closes the group -->
        <Style x:Key="GroupToggle" TargetType="ToggleButton">
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
            <Setter Property="HorizontalAlignment" Value="Stretch"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="ToggleButton">
                        <Border x:Name="Bd" Background="Transparent" BorderBrush="Transparent" BorderThickness="1" CornerRadius="4" Padding="0,0,10,0">
                            <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                                <Path x:Name="Arrow" Data="M 0,0 L 5,4.5 L 0,9 Z" Fill="#6B7280" Width="5" Height="9" Margin="2,0,12,0"
                                      VerticalAlignment="Center" RenderTransformOrigin="0.5,0.5">
                                    <Path.RenderTransform><RotateTransform Angle="0"/></Path.RenderTransform>
                                </Path>
                                <ContentPresenter VerticalAlignment="Center"/>
                            </StackPanel>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsChecked" Value="True">
                                <Setter TargetName="Arrow" Property="RenderTransform">
                                    <Setter.Value><RotateTransform Angle="90"/></Setter.Value>
                                </Setter>
                            </Trigger>
                            <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Arrow" Property="Fill" Value="#111827"/></Trigger>
                            <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="Bd" Property="BorderBrush" Value="#2563EB"/></Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <Style TargetType="ComboBox">
            <Setter Property="Height" Value="34"/>
            <Setter Property="VerticalContentAlignment" Value="Center"/>
            <Setter Property="Padding" Value="8,4"/>
        </Style>

        <!-- Grid look -->
        <Style TargetType="DataGridColumnHeader">
            <Setter Property="Background" Value="#F9FAFB"/>
            <Setter Property="Foreground" Value="#6B7280"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="FontSize" Value="12"/>
            <Setter Property="Padding" Value="10,9"/>
            <Setter Property="BorderBrush" Value="#E5E7EB"/>
            <Setter Property="BorderThickness" Value="0,0,0,1"/>
        </Style>
        <Style TargetType="DataGridCell">
            <Setter Property="BorderThickness" Value="0"/>
            <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
            <Setter Property="Padding" Value="10,0"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="DataGridCell">
                        <Border Background="Transparent" Padding="{TemplateBinding Padding}">
                            <ContentPresenter VerticalAlignment="Center"/>
                        </Border>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
            <Style.Triggers>
                <Trigger Property="IsSelected" Value="True">
                    <Setter Property="Foreground" Value="#111827"/>
                </Trigger>
            </Style.Triggers>
        </Style>
        <Style TargetType="DataGridRow">
            <Setter Property="Background" Value="White"/>
            <Style.Triggers>
                <Trigger Property="IsMouseOver" Value="True"><Setter Property="Background" Value="#F9FAFB"/></Trigger>
                <Trigger Property="IsSelected" Value="True"><Setter Property="Background" Value="#F3F4F6"/></Trigger>
                <DataTrigger Binding="{Binding IsSelected}" Value="True"><Setter Property="Background" Value="#EFF6FF"/></DataTrigger>
            </Style.Triggers>
        </Style>

        <!-- Sidebar entry: a radio button that looks like a menu row -->
        <Style x:Key="Nav" TargetType="RadioButton">
            <Setter Property="GroupName" Value="Nav"/>
            <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
            <Setter Property="Foreground" Value="#374151"/>
            <Setter Property="FontSize" Value="13.5"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Margin" Value="0,0,0,2"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="RadioButton">
                        <Border x:Name="Bd" Background="Transparent" BorderBrush="Transparent" BorderThickness="1" CornerRadius="6" Padding="12,9">
                            <ContentPresenter VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="Background" Value="#F3F4F6"/></Trigger>
                            <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="Bd" Property="BorderBrush" Value="#2563EB"/></Trigger>
                            <Trigger Property="IsChecked" Value="True">
                                <Setter TargetName="Bd" Property="Background" Value="#DBEAFE"/>
                                <Setter Property="Foreground" Value="#1E40AF"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <!-- Category filter on the cleanup page -->
        <Style x:Key="Tab" TargetType="RadioButton" BasedOn="{StaticResource Nav}">
            <Setter Property="GroupName" Value="CleanCategory"/>
            <Setter Property="FontSize" Value="12.5"/>
            <Setter Property="Margin" Value="0,0,6,0"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="RadioButton">
                        <Border x:Name="Bd" Background="White" BorderBrush="#D1D5DB" BorderThickness="1" CornerRadius="6" Padding="12,6">
                            <ContentPresenter VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="BorderBrush" Value="#60A5FA"/></Trigger>
                            <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="Bd" Property="BorderBrush" Value="#2563EB"/></Trigger>
                            <Trigger Property="IsChecked" Value="True">
                                <Setter TargetName="Bd" Property="Background" Value="#DBEAFE"/>
                                <Setter TargetName="Bd" Property="BorderBrush" Value="#93C5FD"/>
                                <Setter Property="Foreground" Value="#1E40AF"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <Style x:Key="PageTitle" TargetType="TextBlock">
            <Setter Property="FontSize" Value="20"/>
            <Setter Property="FontWeight" Value="Bold"/>
            <Setter Property="Foreground" Value="#111827"/>
        </Style>
        <Style x:Key="PageHint" TargetType="TextBlock">
            <Setter Property="FontSize" Value="12.5"/>
            <Setter Property="Foreground" Value="#6B7280"/>
            <Setter Property="Margin" Value="0,3,0,0"/>
            <Setter Property="TextWrapping" Value="Wrap"/>
        </Style>
        <Style x:Key="CardTitle" TargetType="TextBlock">
            <Setter Property="FontSize" Value="14"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="Foreground" Value="#111827"/>
        </Style>
        <Style x:Key="Card" TargetType="Border">
            <Setter Property="Background" Value="White"/>
            <Setter Property="CornerRadius" Value="8"/>
            <Setter Property="BorderBrush" Value="#E5E7EB"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Padding" Value="16,14"/>
            <Setter Property="Margin" Value="0,0,0,10"/>
        </Style>

        <!-- Label and value rows, used on This PC and About. The value can be selected and copied. -->
        <DataTemplate x:Key="InfoRow">
            <Grid Margin="0,0,0,7">
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="118"/>
                    <ColumnDefinition Width="*"/>
                </Grid.ColumnDefinitions>
                <TextBlock Text="{Binding Label}" Foreground="#6B7280" TextWrapping="Wrap" Margin="0,0,10,0"/>
                <StackPanel Grid.Column="1">
                    <TextBox Text="{Binding Value, Mode=OneWay}" IsReadOnly="True" BorderThickness="0" Background="Transparent" Padding="0" Margin="-2,0,0,0"
                             Foreground="#111827" TextWrapping="Wrap" IsTabStop="False"/>
                    <ProgressBar Value="{Binding Percent, Mode=OneWay}" Maximum="100" Height="6" Margin="0,4,0,2" Foreground="#3B82F6" Background="#E5E7EB" BorderThickness="0"
                                 Visibility="{Binding HasBar, Converter={StaticResource BoolToVis}, FallbackValue=Collapsed}"/>
                </StackPanel>
            </Grid>
        </DataTemplate>
        <DataTemplate x:Key="InfoCard">
            <Border Style="{StaticResource Card}">
                <StackPanel>
                    <TextBlock Text="{Binding Title}" Style="{StaticResource CardTitle}" Margin="0,0,0,10"/>
                    <ItemsControl ItemsSource="{Binding Rows}" ItemTemplate="{StaticResource InfoRow}" Focusable="False"/>
                </StackPanel>
            </Border>
        </DataTemplate>
    </Window.Resources>
    <Grid>
        <Grid.ColumnDefinitions>
            <ColumnDefinition Width="212"/>
            <ColumnDefinition Width="*"/>
        </Grid.ColumnDefinitions>

        <!-- ================= Sidebar ================= -->
        <Border Grid.Column="0" Background="White" BorderBrush="#E5E7EB" BorderThickness="0,0,1,0" Padding="12,16,12,12">
            <DockPanel LastChildFill="False">
                <StackPanel DockPanel.Dock="Top" Orientation="Horizontal" Margin="12,0,0,16">
                    <TextBlock Text="Winsoft" FontSize="20" FontWeight="Bold" Foreground="#111827"/>
                    <TextBlock Text="v$ScriptVersion" FontSize="11.5" Foreground="#6B7280" VerticalAlignment="Bottom" Margin="8,0,0,3"/>
                </StackPanel>
                <StackPanel DockPanel.Dock="Top">
                    <RadioButton x:Name="NavApps"     Style="{StaticResource Nav}" Content="Install apps" IsChecked="True"/>
                    <RadioButton x:Name="NavClean"    Style="{StaticResource Nav}" Content="Free up space"/>
                    <RadioButton x:Name="NavSpecs"    Style="{StaticResource Nav}" Content="This PC"/>
                    <RadioButton x:Name="NavPolicy"   Style="{StaticResource Nav}" Content="Group Policy"/>
                    <RadioButton x:Name="NavSettings" Style="{StaticResource Nav}" Content="Settings"/>
                    <RadioButton x:Name="NavAbout"    Style="{StaticResource Nav}" Content="About"/>
                </StackPanel>
                <StackPanel DockPanel.Dock="Bottom" Margin="4,0,4,4">
                    <TextBlock Text="Package managers" FontSize="12" FontWeight="SemiBold" Foreground="#6B7280" Margin="0,0,0,8"
                               ToolTip="Chocolatey and Scoop are only needed for apps from those sources. Installing an app also sets them up when needed."/>
                    <Grid Margin="0,0,0,7" MinHeight="24">
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="Auto"/>
                            <ColumnDefinition Width="*"/>
                            <ColumnDefinition Width="Auto"/>
                        </Grid.ColumnDefinitions>
                        <Ellipse x:Name="DotWinget" Width="8" Height="8" Fill="#9CA3AF" VerticalAlignment="Center" Margin="0,0,8,0"/>
                        <StackPanel Grid.Column="1" VerticalAlignment="Center">
                            <TextBlock Text="winget" FontSize="12.5" FontWeight="SemiBold" Foreground="#111827"/>
                            <TextBlock x:Name="TxtWingetState" Text="Checking..." Foreground="#6B7280" FontSize="11.5" TextTrimming="CharacterEllipsis"/>
                        </StackPanel>
                        <Button x:Name="BtnSetupWinget" Grid.Column="2" Style="{StaticResource BtnSmall}" Content="Install" Height="24" Visibility="Collapsed"
                                ToolTip="Install winget (App Installer) for this user"/>
                    </Grid>
                    <Grid Margin="0,0,0,7" MinHeight="24">
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="Auto"/>
                            <ColumnDefinition Width="*"/>
                            <ColumnDefinition Width="Auto"/>
                        </Grid.ColumnDefinitions>
                        <Ellipse x:Name="DotChoco" Width="8" Height="8" Fill="#9CA3AF" VerticalAlignment="Center" Margin="0,0,8,0"/>
                        <StackPanel Grid.Column="1" VerticalAlignment="Center">
                            <TextBlock Text="Chocolatey" FontSize="12.5" FontWeight="SemiBold" Foreground="#111827"/>
                            <TextBlock x:Name="TxtChocoState" Text="Checking..." Foreground="#6B7280" FontSize="11.5" TextTrimming="CharacterEllipsis"/>
                        </StackPanel>
                        <Button x:Name="BtnSetupChoco" Grid.Column="2" Style="{StaticResource BtnSmall}" Content="Install" Height="24" Visibility="Collapsed"
                                ToolTip="Install Chocolatey with its official installer (needs an admin prompt)"/>
                    </Grid>
                    <Grid Margin="0,0,0,0" MinHeight="24">
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="Auto"/>
                            <ColumnDefinition Width="*"/>
                            <ColumnDefinition Width="Auto"/>
                        </Grid.ColumnDefinitions>
                        <Ellipse x:Name="DotScoop" Width="8" Height="8" Fill="#9CA3AF" VerticalAlignment="Center" Margin="0,0,8,0"/>
                        <StackPanel Grid.Column="1" VerticalAlignment="Center">
                            <TextBlock Text="Scoop" FontSize="12.5" FontWeight="SemiBold" Foreground="#111827"/>
                            <TextBlock x:Name="TxtScoopState" Text="Checking..." Foreground="#6B7280" FontSize="11.5" TextTrimming="CharacterEllipsis"/>
                        </StackPanel>
                        <Button x:Name="BtnSetupScoop" Grid.Column="2" Style="{StaticResource BtnSmall}" Content="Install" Height="24" Visibility="Collapsed"
                                ToolTip="Install Scoop for the current user with its official installer"/>
                    </Grid>
                </StackPanel>
            </DockPanel>
        </Border>

        <!-- ================= Page 1: Install apps ================= -->
        <Grid x:Name="PageApps" Grid.Column="1" Margin="18,16,18,14">
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>

        <Grid Grid.Row="0" Margin="0,0,0,12">
            <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="Auto"/>
            </Grid.ColumnDefinitions>
            <StackPanel>
                <TextBlock Text="Install apps" Style="{StaticResource PageTitle}"/>
                <TextBlock Text="Tick the apps you want, then press Install. The Status column shows what is already on this PC." Style="{StaticResource PageHint}"/>
            </StackPanel>
            <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center" Margin="12,0,0,0">
                <Button x:Name="BtnRefreshInstalled" Style="{StaticResource Btn}" Content="Refresh status" Margin="0,0,8,0"
                        ToolTip="Check again which apps are installed"/>
                <Button x:Name="BtnImport" Style="{StaticResource Btn}" Content="Import list..."
                        ToolTip="Load a UniGetUI export (.json) and tick its apps"/>
            </StackPanel>
        </Grid>

        <!-- Search and filters -->
        <Border Grid.Row="1" Background="White" CornerRadius="8" Padding="10" BorderBrush="#E5E7EB" BorderThickness="1" Margin="0,0,0,10">
            <StackPanel>
                <Grid>
                    <TextBox x:Name="TxtSearch" Height="34" Padding="8,0" VerticalContentAlignment="Center" BorderBrush="#D1D5DB"
                             ToolTip="Search by name, package ID, group or tag (Ctrl+F). Esc clears."/>
                    <TextBlock x:Name="TxtSearchHint" Text="Search apps by name, ID, group or tag   (Ctrl+F)" Foreground="#6B7280"
                               VerticalAlignment="Center" Margin="11,0,0,0" IsHitTestVisible="False"/>
                </Grid>
                <DockPanel Margin="0,8,0,0" LastChildFill="False">
                    <ComboBox x:Name="CmbGroup"  Width="200" Margin="0,0,8,0" ToolTip="Show one group"/>
                    <ComboBox x:Name="CmbTag"    Width="140" Margin="0,0,8,0" ToolTip="Show one tag"/>
                    <ComboBox x:Name="CmbStatus" Width="130" Margin="0,0,8,0" ToolTip="Show installed or not installed apps"/>
                    <ComboBox x:Name="CmbSource" Width="140" Margin="0,0,12,0" ToolTip="Show apps from one package manager"/>
                    <CheckBox x:Name="ChkSelectedOnly" Content="Ticked only" VerticalAlignment="Center"
                              Foreground="#374151" ToolTip="Show only the apps you have ticked"/>
                    <Button x:Name="BtnReset" DockPanel.Dock="Right" Style="{StaticResource Btn}" Content="Clear filters"/>
                </DockPanel>
            </StackPanel>
        </Border>

        <!-- Presets (buttons are created from the catalog) -->
        <Grid Grid.Row="2" Margin="2,0,2,10">
            <Grid.ColumnDefinitions>
                <ColumnDefinition Width="Auto"/>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="Auto"/>
            </Grid.ColumnDefinitions>
            <TextBlock Grid.Column="0" Text="Presets" FontSize="12.5" FontWeight="SemiBold" Foreground="#374151" VerticalAlignment="Center" Margin="0,0,12,0"
                       ToolTip="A preset replaces the current ticks with its own list of apps"/>
            <WrapPanel x:Name="PresetPanel" Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center"/>
            <CheckBox x:Name="ChkSkipInstalledPreset" Grid.Column="2" Content="Skip apps already installed" IsChecked="True"
                      VerticalAlignment="Center" FontSize="12.5" Foreground="#374151"/>
        </Grid>

        <!-- App list -->
        <Border Grid.Row="3" Background="White" CornerRadius="8" BorderBrush="#E5E7EB" BorderThickness="1" ClipToBounds="True">
            <Grid>
                <DataGrid x:Name="GridApps" AutoGenerateColumns="False" CanUserAddRows="False" CanUserDeleteRows="False"
                          CanUserResizeRows="False" HeadersVisibility="Column" GridLinesVisibility="Horizontal" HorizontalGridLinesBrush="#F3F4F6"
                          RowHeight="46" Background="White" BorderThickness="0" SelectionMode="Single" SelectionUnit="FullRow"
                          EnableRowVirtualization="True" VirtualizingPanel.VirtualizationMode="Recycling" IsReadOnly="False"
                          VirtualizingPanel.IsVirtualizingWhenGrouping="True" VirtualizingPanel.ScrollUnit="Pixel">
                    <!-- One collapsible header per catalog group. The header binds to Items[0].GroupState,
                         the AppGroup object all apps of the group share (71-ViewModel.ps1). -->
                    <DataGrid.GroupStyle>
                        <GroupStyle>
                            <GroupStyle.Panel>
                                <ItemsPanelTemplate><DataGridRowsPresenter/></ItemsPanelTemplate>
                            </GroupStyle.Panel>
                            <GroupStyle.ContainerStyle>
                                <Style TargetType="GroupItem">
                                    <Setter Property="Template">
                                        <Setter.Value>
                                            <ControlTemplate TargetType="GroupItem">
                                                <StackPanel>
                                                    <Border Background="#F9FAFB" BorderBrush="#E5E7EB" BorderThickness="0,0,0,1" Height="38">
                                                        <Grid>
                                                            <Grid.ColumnDefinitions>
                                                                <ColumnDefinition Width="46"/>
                                                                <ColumnDefinition Width="*"/>
                                                            </Grid.ColumnDefinitions>
                                                            <CheckBox IsChecked="{Binding Items[0].GroupState.TickState, Mode=TwoWay}" HorizontalAlignment="Center" VerticalAlignment="Center"
                                                                      ToolTip="Tick or untick every app shown in this group"/>
                                                            <ToggleButton Grid.Column="1" Style="{StaticResource GroupToggle}"
                                                                          IsChecked="{Binding Items[0].GroupState.IsExpanded, Mode=TwoWay}"
                                                                          ToolTip="Show or hide the apps in this group">
                                                                <StackPanel Orientation="Horizontal">
                                                                    <TextBlock Text="{Binding Name}" FontWeight="SemiBold" Foreground="#111827"/>
                                                                    <TextBlock Text="{Binding ItemCount, StringFormat='({0})'}" Foreground="#6B7280" Margin="6,0,0,0"/>
                                                                    <TextBlock Text="{Binding Items[0].GroupState.TickedText}" Foreground="#1D4ED8" FontSize="12" FontWeight="SemiBold"
                                                                               VerticalAlignment="Center" Margin="12,0,0,0"/>
                                                                </StackPanel>
                                                            </ToggleButton>
                                                        </Grid>
                                                    </Border>
                                                    <ItemsPresenter Visibility="{Binding Items[0].GroupState.IsExpanded, Converter={StaticResource BoolToVis}}"/>
                                                </StackPanel>
                                            </ControlTemplate>
                                        </Setter.Value>
                                    </Setter>
                                </Style>
                            </GroupStyle.ContainerStyle>
                        </GroupStyle>
                    </DataGrid.GroupStyle>
                    <DataGrid.Columns>
                        <DataGridTemplateColumn Width="46" CanUserSort="False" CanUserResize="False">
                            <DataGridTemplateColumn.Header>
                                <CheckBox x:Name="ChkHeaderSelect" ToolTip="Tick or untick every app in the list below"/>
                            </DataGridTemplateColumn.Header>
                            <DataGridTemplateColumn.CellTemplate>
                                <DataTemplate>
                                    <CheckBox IsChecked="{Binding IsSelected, Mode=TwoWay, UpdateSourceTrigger=PropertyChanged}"
                                              HorizontalAlignment="Center" VerticalAlignment="Center" Focusable="False"/>
                                </DataTemplate>
                            </DataGridTemplateColumn.CellTemplate>
                        </DataGridTemplateColumn>
                        <DataGridTemplateColumn Width="*" MinWidth="220" SortMemberPath="Name" IsReadOnly="True">
                            <DataGridTemplateColumn.Header>
                                <StackPanel Orientation="Horizontal">
                                    <TextBlock Text="App" VerticalAlignment="Center" Margin="0,0,14,0"/>
                                    <Button x:Name="BtnExpandGroups" Style="{StaticResource BtnLink}" Content="Expand all" ToolTip="Open every group"/>
                                    <Button x:Name="BtnCollapseGroups" Style="{StaticResource BtnLink}" Content="Collapse all" Margin="2,0,0,0" ToolTip="Close every group"/>
                                </StackPanel>
                            </DataGridTemplateColumn.Header>
                            <DataGridTemplateColumn.CellTemplate>
                                <DataTemplate>
                                    <StackPanel VerticalAlignment="Center" ToolTip="{Binding Note}">
                                        <StackPanel Orientation="Horizontal">
                                            <TextBlock Text="{Binding Name}" FontWeight="SemiBold" Foreground="#111827" TextTrimming="CharacterEllipsis"/>
                                            <Border Background="#FEF3C7" CornerRadius="4" Padding="5,0" Margin="6,0,0,0" VerticalAlignment="Center"
                                                    Visibility="{Binding IsPaid, Converter={StaticResource BoolToVis}}" ToolTip="Needs a license">
                                                <TextBlock Text="Paid" FontSize="10.5" FontWeight="SemiBold" Foreground="#92400E"/>
                                            </Border>
                                            <Border Background="#F3F4F6" CornerRadius="4" Padding="5,0" Margin="6,0,0,0" VerticalAlignment="Center"
                                                    Visibility="{Binding IsLegacy, Converter={StaticResource BoolToVis}}" ToolTip="Older version, kept for apps that still need it">
                                                <TextBlock Text="Legacy" FontSize="10.5" FontWeight="SemiBold" Foreground="#4B5563"/>
                                            </Border>
                                        </StackPanel>
                                        <TextBlock Text="{Binding Id}" FontSize="11.5" Foreground="#6B7280" TextTrimming="CharacterEllipsis" Margin="0,1,0,0"/>
                                    </StackPanel>
                                </DataTemplate>
                            </DataGridTemplateColumn.CellTemplate>
                        </DataGridTemplateColumn>
                        <DataGridTemplateColumn Header="Status" Width="122" SortMemberPath="InstallStatus" IsReadOnly="True">
                            <DataGridTemplateColumn.CellTemplate>
                                <DataTemplate>
                                    <Border Background="{Binding StatusBackground}" CornerRadius="10" Padding="8,2" HorizontalAlignment="Left" VerticalAlignment="Center">
                                        <StackPanel Orientation="Horizontal">
                                            <Ellipse Width="7" Height="7" Fill="{Binding StatusColor}" VerticalAlignment="Center" Margin="0,0,6,0"/>
                                            <TextBlock Text="{Binding InstallStatus}" Foreground="{Binding StatusColor}" FontSize="12" FontWeight="SemiBold"/>
                                        </StackPanel>
                                    </Border>
                                </DataTemplate>
                            </DataGridTemplateColumn.CellTemplate>
                        </DataGridTemplateColumn>
                        <DataGridTextColumn Header="Installed version" Binding="{Binding InstalledVersion}" Width="118" IsReadOnly="True" Foreground="#4B5563"/>
                        <DataGridTextColumn Header="Tags" Binding="{Binding TagsDisplay}" Width="130" IsReadOnly="True" Foreground="#6B7280"/>
                        <DataGridTextColumn Header="Source" Binding="{Binding ManagerLabel}" Width="126" IsReadOnly="True" Foreground="#374151"/>
                    </DataGrid.Columns>
                </DataGrid>
                <StackPanel x:Name="PanelEmpty" HorizontalAlignment="Center" VerticalAlignment="Center" Visibility="Collapsed" IsHitTestVisible="False">
                    <TextBlock Text="No apps match your search and filters." FontSize="14" FontWeight="SemiBold" Foreground="#374151" HorizontalAlignment="Center"/>
                    <TextBlock Text="Press Clear filters to see every app again." FontSize="12.5" Foreground="#6B7280" HorizontalAlignment="Center" Margin="0,4,0,0"/>
                </StackPanel>
            </Grid>
        </Border>

        <!-- Footer -->
        <Grid Grid.Row="4" Margin="0,12,0,0">
            <Grid.ColumnDefinitions>
                <ColumnDefinition Width="Auto"/>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="Auto"/>
            </Grid.ColumnDefinitions>
            <StackPanel Grid.Column="0" Orientation="Horizontal" VerticalAlignment="Center">
                <Button x:Name="BtnSelectVisible" Style="{StaticResource Btn}" Content="Tick all shown" Margin="0,0,8,0"
                        ToolTip="Tick every app in the list as it is filtered now"/>
                <Button x:Name="BtnDeselectAll" Style="{StaticResource Btn}" Content="Untick all"/>
            </StackPanel>

            <StackPanel Grid.Column="1" VerticalAlignment="Center" Margin="16,0">
                <TextBlock x:Name="TxtStatus" FontSize="13" FontWeight="SemiBold" Foreground="#374151" Text="Showing 0 apps"/>
                <TextBlock x:Name="TxtSelectionHint" FontSize="11.5" Foreground="#6B7280" TextTrimming="CharacterEllipsis" Margin="0,2,0,0"
                           Text="Tip: double-click a row or press Space to tick it."/>
            </StackPanel>

            <StackPanel Grid.Column="2" Orientation="Horizontal" VerticalAlignment="Center">
                <CheckBox x:Name="ChkRunAsAdmin" Content="Run as administrator" IsChecked="False" VerticalAlignment="Center" Margin="0,0,14,0"
                          FontSize="12" Foreground="#374151"
                          ToolTip="Off (default): installers ask for admin rights only when they need them, and per-user apps install for the signed-in user. On: one admin prompt for the whole batch, but per-user apps (Discord, Spotify, Store apps, Scoop apps...) go to the admin account that approved it."/>
                <Button x:Name="BtnExport" Style="{StaticResource Btn}" Content="Export..." Height="38" Margin="0,0,10,0"
                        ToolTip="Save the ticked apps as a UniGetUI list (.json) or as an install script (.ps1)"/>
                <Button x:Name="BtnInstall" Style="{StaticResource BtnPrimary}" Content="Install 0 apps" Height="38" Padding="22,0" FontSize="14"/>
            </StackPanel>
        </Grid>
        </Grid>

        <!-- ================= Page 2: Free up space ================= -->
        <Grid x:Name="PageClean" Grid.Column="1" Margin="18,16,18,14" Visibility="Collapsed">
            <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="*"/>
                <RowDefinition Height="Auto"/>
            </Grid.RowDefinitions>
            <Grid Grid.Row="0" Margin="0,0,0,12">
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>
                <StackPanel>
                    <TextBlock Text="Free up space" Style="{StaticResource PageTitle}"/>
                    <TextBlock x:Name="TxtDrives" Style="{StaticResource PageHint}"/>
                </StackPanel>
                <Button x:Name="BtnCleanScan" Grid.Column="1" Style="{StaticResource BtnPrimary}" Content="Scan this PC" VerticalAlignment="Center" Margin="12,0,0,0"/>
            </Grid>
            <WrapPanel x:Name="CleanTabs" Grid.Row="1" Margin="0,0,0,10" Visibility="Collapsed">
                <RadioButton x:Name="TabAll"      Style="{StaticResource Tab}" Tag="" Content="All" IsChecked="True"/>
                <RadioButton x:Name="TabPackages" Style="{StaticResource Tab}" Tag="Package caches" Content="Package caches"/>
                <RadioButton x:Name="TabProjects" Style="{StaticResource Tab}" Tag="Projects" Content="Projects"/>
                <RadioButton x:Name="TabDocker"   Style="{StaticResource Tab}" Tag="Docker and WSL" Content="Docker and WSL"/>
                <RadioButton x:Name="TabEditors"  Style="{StaticResource Tab}" Tag="Editors and AI" Content="Editors and AI"/>
            </WrapPanel>
            <Border Grid.Row="2" Background="White" CornerRadius="8" BorderBrush="#E5E7EB" BorderThickness="1" ClipToBounds="True">
                <Grid>
                    <DataGrid x:Name="GridClean" AutoGenerateColumns="False" CanUserAddRows="False" CanUserDeleteRows="False" Visibility="Collapsed"
                              CanUserResizeRows="False" HeadersVisibility="Column" GridLinesVisibility="Horizontal" HorizontalGridLinesBrush="#F3F4F6"
                              RowHeight="50" Background="White" BorderThickness="0" SelectionMode="Single" SelectionUnit="FullRow"
                              EnableRowVirtualization="True" VirtualizingPanel.VirtualizationMode="Recycling" IsReadOnly="False">
                        <DataGrid.Columns>
                            <DataGridTemplateColumn Width="46" CanUserSort="False" CanUserResize="False">
                                <DataGridTemplateColumn.CellTemplate>
                                    <DataTemplate>
                                        <CheckBox IsChecked="{Binding IsSelected, Mode=TwoWay, UpdateSourceTrigger=PropertyChanged}"
                                                  HorizontalAlignment="Center" VerticalAlignment="Center" Focusable="False"/>
                                    </DataTemplate>
                                </DataGridTemplateColumn.CellTemplate>
                            </DataGridTemplateColumn>
                            <DataGridTemplateColumn Header="Item" Width="*" MinWidth="260" SortMemberPath="Name" IsReadOnly="True">
                                <DataGridTemplateColumn.CellTemplate>
                                    <DataTemplate>
                                        <StackPanel VerticalAlignment="Center" ToolTip="{Binding Detail}">
                                            <TextBlock Text="{Binding Name}" FontWeight="SemiBold" Foreground="#111827" TextTrimming="CharacterEllipsis"/>
                                            <TextBlock Text="{Binding Detail}" FontSize="11.5" Foreground="#6B7280" TextTrimming="CharacterEllipsis" Margin="0,1,0,0"/>
                                        </StackPanel>
                                    </DataTemplate>
                                </DataGridTemplateColumn.CellTemplate>
                            </DataGridTemplateColumn>
                            <DataGridTextColumn Header="Size" Binding="{Binding SizeText}" SortMemberPath="Size" Width="112" IsReadOnly="True" Foreground="#111827" FontWeight="SemiBold"/>
                            <DataGridTextColumn Header="Last used" Binding="{Binding LastUsedText}" SortMemberPath="LastUsed" Width="112" IsReadOnly="True" Foreground="#4B5563"/>
                            <DataGridTemplateColumn Header="How it comes back" Width="330" SortMemberPath="Level" IsReadOnly="True">
                                <DataGridTemplateColumn.CellTemplate>
                                    <DataTemplate>
                                        <Grid ToolTip="{Binding Note}">
                                            <Grid.ColumnDefinitions>
                                                <ColumnDefinition Width="Auto"/>
                                                <ColumnDefinition Width="*"/>
                                            </Grid.ColumnDefinitions>
                                            <Border Background="{Binding LevelBackground}" CornerRadius="10" Padding="8,2" VerticalAlignment="Center">
                                                <TextBlock Text="{Binding Level}" Foreground="{Binding LevelColor}" FontSize="12" FontWeight="SemiBold"/>
                                            </Border>
                                            <Grid Grid.Column="1" Margin="8,0,4,0">
                                                <TextBlock Text="{Binding Note}" FontSize="11.5" Foreground="#6B7280" TextWrapping="Wrap" MaxHeight="34"
                                                           TextTrimming="CharacterEllipsis" VerticalAlignment="Center"/>
                                            </Grid>
                                        </Grid>
                                    </DataTemplate>
                                </DataGridTemplateColumn.CellTemplate>
                            </DataGridTemplateColumn>
                        </DataGrid.Columns>
                    </DataGrid>
                    <StackPanel x:Name="PanelCleanEmpty" HorizontalAlignment="Center" VerticalAlignment="Center" MaxWidth="520">
                        <TextBlock x:Name="TxtCleanEmptyTitle" Text="Find what your dev tools left behind" FontSize="15" FontWeight="SemiBold" Foreground="#374151" HorizontalAlignment="Center" TextAlignment="Center" TextWrapping="Wrap"/>
                        <TextBlock x:Name="TxtCleanEmptyText" FontSize="12.5" Foreground="#6B7280" HorizontalAlignment="Center" TextAlignment="Center" TextWrapping="Wrap" Margin="0,6,0,0"
                                   Text="The scan looks at package caches, project folders, Docker, WSL and editor caches. It only reads. You choose what to clean afterwards."/>
                    </StackPanel>
                </Grid>
            </Border>
            <Grid Grid.Row="3" Margin="0,12,0,0">
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>
                <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                    <Button x:Name="BtnCleanSuggested" Style="{StaticResource Btn}" Content="Tick suggested" Margin="0,0,8,0" IsEnabled="False"
                            ToolTip="Tick only what comes back by itself. In projects, only those you have not changed for a while (see Settings)."/>
                    <Button x:Name="BtnCleanNone" Style="{StaticResource Btn}" Content="Untick all" IsEnabled="False"/>
                </StackPanel>
                <StackPanel Grid.Column="1" VerticalAlignment="Center" Margin="16,0">
                    <TextBlock x:Name="TxtCleanStatus" FontSize="13" FontWeight="SemiBold" Foreground="#374151" Text="Not scanned yet" TextTrimming="CharacterEllipsis"/>
                    <TextBlock x:Name="TxtCleanHint" FontSize="11.5" Foreground="#6B7280" TextTrimming="CharacterEllipsis" Margin="0,2,0,0"/>
                </StackPanel>
                <Button x:Name="BtnClean" Grid.Column="2" Style="{StaticResource BtnPrimary}" Content="Clean" Height="38" Padding="22,0" FontSize="14" IsEnabled="False"/>
            </Grid>
        </Grid>

        <!-- ================= Page 3: Group Policy ================= -->
        <Grid x:Name="PagePolicy" Grid.Column="1" Margin="18,16,18,14" Visibility="Collapsed">
            <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="*"/>
                <RowDefinition Height="Auto"/>
            </Grid.RowDefinitions>
            <StackPanel Grid.Row="0" Margin="0,0,0,12">
                <TextBlock Text="Group Policy" Style="{StaticResource PageTitle}"/>
                <TextBlock Style="{StaticResource PageHint}"
                           Text="Back up and restore Local Group Policy: Administrative Templates, security options and audit policy. Not included: registry changes made outside Group Policy, and policies set for single users."/>
            </StackPanel>
            <Border x:Name="CardLgpo" Grid.Row="1" Style="{StaticResource Card}">
                <Grid>
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="*"/>
                        <ColumnDefinition Width="Auto"/>
                    </Grid.ColumnDefinitions>
                    <StackPanel VerticalAlignment="Center">
                        <TextBlock Text="LGPO.exe is needed first" Style="{StaticResource CardTitle}"/>
                        <TextBlock x:Name="TxtLgpo" Style="{StaticResource PageHint}" Text="Microsoft's tool for Local Group Policy. Winsoft checks its Microsoft signature before using it."/>
                    </StackPanel>
                    <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center" Margin="12,0,0,0">
                        <Button x:Name="BtnLgpoBrowse" Style="{StaticResource Btn}" Content="I have it..." Margin="0,0,8,0" ToolTip="Choose LGPO.exe on this PC"/>
                        <Button x:Name="BtnLgpoDownload" Style="{StaticResource BtnPrimary}" Content="Install LGPO" ToolTip="Installs it with winget, or downloads it from Microsoft when winget is not available"/>
                    </StackPanel>
                </Grid>
            </Border>
            <Border Grid.Row="2" Style="{StaticResource Card}">
                <Grid>
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="Auto"/>
                        <ColumnDefinition Width="*"/>
                        <ColumnDefinition Width="Auto"/>
                    </Grid.ColumnDefinitions>
                    <TextBlock Text="Description" VerticalAlignment="Center" Foreground="#374151" Margin="0,0,10,0"/>
                    <TextBox x:Name="TxtPolicyDescription" Grid.Column="1" Height="34" Padding="8,0" VerticalContentAlignment="Center" BorderBrush="#D1D5DB" MaxLength="120"
                             ToolTip="Optional, for example: before changing privacy policies"/>
                    <Button x:Name="BtnPolicyBackup" Grid.Column="2" Style="{StaticResource BtnPrimary}" Content="Back up now" Margin="10,0,0,0"/>
                </Grid>
            </Border>
            <Border Grid.Row="3" Background="White" CornerRadius="8" BorderBrush="#E5E7EB" BorderThickness="1" ClipToBounds="True">
                <Grid>
                    <DataGrid x:Name="GridPolicy" AutoGenerateColumns="False" CanUserAddRows="False" CanUserDeleteRows="False" IsReadOnly="True"
                              CanUserResizeRows="False" HeadersVisibility="Column" GridLinesVisibility="Horizontal" HorizontalGridLinesBrush="#F3F4F6"
                              RowHeight="42" Background="White" BorderThickness="0" SelectionMode="Single" SelectionUnit="FullRow">
                        <DataGrid.RowStyle>
                            <Style TargetType="DataGridRow">
                                <Setter Property="Background" Value="White"/>
                                <Style.Triggers>
                                    <Trigger Property="IsMouseOver" Value="True"><Setter Property="Background" Value="#F9FAFB"/></Trigger>
                                    <Trigger Property="IsSelected" Value="True"><Setter Property="Background" Value="#DBEAFE"/></Trigger>
                                </Style.Triggers>
                            </Style>
                        </DataGrid.RowStyle>
                        <DataGrid.Columns>
                            <DataGridTextColumn Header="Date" Binding="{Binding DateText}" Width="150" Foreground="#111827" FontWeight="SemiBold"/>
                            <DataGridTextColumn Header="Description" Binding="{Binding Description}" Width="*" Foreground="#374151"/>
                            <DataGridTextColumn Header="Computer" Binding="{Binding Computer}" Width="150" Foreground="#4B5563"/>
                            <DataGridTextColumn Header="Contains" Binding="{Binding Contents}" Width="220" Foreground="#4B5563"/>
                        </DataGrid.Columns>
                    </DataGrid>
                    <TextBlock x:Name="TxtPolicyEmpty" Text="No backups in this folder yet." FontSize="14" FontWeight="SemiBold" Foreground="#374151"
                               HorizontalAlignment="Center" VerticalAlignment="Center" IsHitTestVisible="False"/>
                </Grid>
            </Border>
            <Grid Grid.Row="4" Margin="0,12,0,0">
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>
                <Button x:Name="BtnPolicyFolder" Style="{StaticResource Btn}" Content="Open folder" VerticalAlignment="Center"/>
                <TextBlock x:Name="TxtPolicyStatus" Grid.Column="1" FontSize="12.5" Foreground="#4B5563" VerticalAlignment="Center" Margin="16,0" TextWrapping="Wrap" MaxHeight="36" TextTrimming="CharacterEllipsis"/>
                <StackPanel Grid.Column="2" Orientation="Horizontal" VerticalAlignment="Center">
                    <CheckBox x:Name="ChkPolicyExact" Content="Also remove policies added since" IsChecked="True" VerticalAlignment="Center" Margin="0,0,14,0" Foreground="#374151"
                              ToolTip="On: Administrative Templates end up exactly as in the backup. Off: the backup is added on top of the current policy, and newer policies stay."/>
                    <Button x:Name="BtnPolicyRestore" Style="{StaticResource BtnPrimary}" Content="Restore..." Height="38" Padding="22,0" FontSize="14" IsEnabled="False"/>
                </StackPanel>
            </Grid>
        </Grid>

        <!-- ================= Page 4: Settings ================= -->
        <ScrollViewer x:Name="PageSettings" Grid.Column="1" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
            <StackPanel Margin="18,16,18,14" MaxWidth="760" HorizontalAlignment="Left">
                <TextBlock Text="Settings" Style="{StaticResource PageTitle}"/>
                <TextBlock Text="Changes are saved right away." Style="{StaticResource PageHint}" Margin="0,3,0,12"/>
                <Border Style="{StaticResource Card}">
                    <StackPanel>
                        <TextBlock Text="How to delete" Style="{StaticResource CardTitle}"/>
                        <RadioButton x:Name="RadSmart" GroupName="DeleteMode" Tag="smart" Margin="0,10,0,0">
                            <StackPanel>
                                <TextBlock Text="Delete caches for good, move project folders to the Recycle Bin (recommended)" Foreground="#111827"/>
                                <TextBlock Text="Caches free space at once. Project folders can still be restored; their space comes back when you empty the Recycle Bin." Style="{StaticResource PageHint}"/>
                            </StackPanel>
                        </RadioButton>
                        <RadioButton x:Name="RadRecycle" GroupName="DeleteMode" Tag="recycle" Margin="0,10,0,0">
                            <StackPanel>
                                <TextBlock Text="Move everything to the Recycle Bin" Foreground="#111827"/>
                                <TextBlock Text="Safest, but no space is freed until you empty the Recycle Bin. Slower for large caches." Style="{StaticResource PageHint}"/>
                            </StackPanel>
                        </RadioButton>
                        <RadioButton x:Name="RadPermanent" GroupName="DeleteMode" Tag="permanent" Margin="0,10,0,0">
                            <StackPanel>
                                <TextBlock Text="Delete everything for good" Foreground="#111827"/>
                                <TextBlock Text="Frees all space at once. Nothing can be restored." Style="{StaticResource PageHint}"/>
                            </StackPanel>
                        </RadioButton>
                        <TextBlock Text="Loose files inside a cache folder, Docker and pnpm never use the Recycle Bin." Style="{StaticResource PageHint}" Margin="0,10,0,0"/>
                    </StackPanel>
                </Border>
                <Border Style="{StaticResource Card}">
                    <StackPanel>
                        <TextBlock Text="Project folders to scan" Style="{StaticResource CardTitle}"/>
                        <ListBox x:Name="LstProjects" Height="116" Margin="0,10,0,8" BorderBrush="#D1D5DB"/>
                        <StackPanel Orientation="Horizontal">
                            <Button x:Name="BtnProjectAdd" Style="{StaticResource Btn}" Content="Add folder..." Margin="0,0,8,0"/>
                            <Button x:Name="BtnProjectRemove" Style="{StaticResource Btn}" Content="Remove from list" IsEnabled="False"/>
                        </StackPanel>
                        <StackPanel Orientation="Horizontal" Margin="0,14,0,0">
                            <TextBlock Text="Suggest cleaning a project after" VerticalAlignment="Center" Foreground="#111827"/>
                            <ComboBox x:Name="CmbMinAge" Width="110" Margin="10,0,10,0"/>
                            <TextBlock Text="without changes" VerticalAlignment="Center" Foreground="#111827"/>
                        </StackPanel>
                    </StackPanel>
                </Border>
                <Border Style="{StaticResource Card}">
                    <StackPanel>
                        <TextBlock Text="Group Policy backups" Style="{StaticResource CardTitle}"/>
                        <Grid Margin="0,10,0,0">
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="Auto"/>
                            </Grid.ColumnDefinitions>
                            <TextBox x:Name="TxtPolicyFolder" Height="34" Padding="8,0" VerticalContentAlignment="Center" IsReadOnly="True" BorderBrush="#D1D5DB" Background="#F9FAFB"/>
                            <Button x:Name="BtnPolicyFolderChange" Grid.Column="1" Style="{StaticResource Btn}" Content="Change..." Margin="8,0,0,0"/>
                        </Grid>
                        <TextBlock Text="Folders made by LGPO-Tool.bat (GPO_...) are listed too." Style="{StaticResource PageHint}" Margin="0,8,0,0"/>
                    </StackPanel>
                </Border>
            </StackPanel>
        </ScrollViewer>

        <!-- ================= Page 5: This PC ================= -->
        <Grid x:Name="PageSpecs" Grid.Column="1" Margin="18,16,0,0" Visibility="Collapsed">
            <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="*"/>
            </Grid.RowDefinitions>
            <Grid Margin="0,0,18,12">
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>
                <StackPanel>
                    <TextBlock Text="This PC" Style="{StaticResource PageTitle}"/>
                    <TextBlock x:Name="TxtSpecStatus" Style="{StaticResource PageHint}"/>
                </StackPanel>
                <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center" Margin="12,0,0,0">
                    <CheckBox x:Name="ChkSpecPrivate" Content="Copy serial number and addresses too" VerticalAlignment="Center" Foreground="#374151" Margin="0,0,12,0"
                              ToolTip="Leave this off when you post the specs in public"/>
                    <Button x:Name="BtnSpecRefresh" Style="{StaticResource Btn}" Content="Refresh" Margin="0,0,8,0"/>
                    <Button x:Name="BtnSpecCopy" Style="{StaticResource BtnPrimary}" Content="Copy specs" IsEnabled="False"/>
                </StackPanel>
            </Grid>
            <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto">
                <Grid Margin="0,0,18,4">
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="*"/>
                        <ColumnDefinition Width="10"/>
                        <ColumnDefinition Width="*"/>
                    </Grid.ColumnDefinitions>
                    <ItemsControl x:Name="ListSpecLeft" ItemTemplate="{StaticResource InfoCard}" Focusable="False"/>
                    <ItemsControl x:Name="ListSpecRight" Grid.Column="2" ItemTemplate="{StaticResource InfoCard}" Focusable="False"/>
                </Grid>
            </ScrollViewer>
        </Grid>

        <!-- ================= Page 6: About ================= -->
        <ScrollViewer x:Name="PageAbout" Grid.Column="1" VerticalScrollBarVisibility="Auto" Visibility="Collapsed">
            <StackPanel Margin="18,16,18,14" MaxWidth="760" HorizontalAlignment="Left">
                <TextBlock Text="About" Style="{StaticResource PageTitle}"/>
                <TextBlock Text="$ScriptName" Style="{StaticResource PageHint}" Margin="0,3,0,12"/>
                <Border Style="{StaticResource Card}">
                    <StackPanel>
                        <ItemsControl x:Name="ListAbout" ItemTemplate="{StaticResource InfoRow}" Focusable="False"/>
                        <StackPanel Orientation="Horizontal" Margin="0,8,0,0">
                            <Button x:Name="BtnAboutGitHub" Style="{StaticResource Btn}" Content="Open on GitHub" Margin="0,0,8,0"/>
                            <Button x:Name="BtnAboutIssues" Style="{StaticResource Btn}" Content="Report a problem"/>
                        </StackPanel>
                    </StackPanel>
                </Border>
                <Border Style="{StaticResource Card}">
                    <StackPanel>
                        <TextBlock Text="What it does" Style="{StaticResource CardTitle}"/>
                        <TextBlock Text="Install apps" FontWeight="SemiBold" Foreground="#111827" Margin="0,10,0,0"/>
                        <TextBlock Text="Shows what is installed and installs ticked apps with winget, pip, Chocolatey or Scoop. Imports UniGetUI lists, exports lists and standalone install scripts." Style="{StaticResource PageHint}"/>
                        <TextBlock Text="Free up space" FontWeight="SemiBold" Foreground="#111827" Margin="0,10,0,0"/>
                        <TextBlock Text="Cleans package caches, project folders, Docker, WSL disks, and editor and AI caches." Style="{StaticResource PageHint}"/>
                        <TextBlock Text="This PC" FontWeight="SemiBold" Foreground="#111827" Margin="0,10,0,0"/>
                        <TextBlock Text="Shows the specs of this PC. They stay on this PC." Style="{StaticResource PageHint}"/>
                        <TextBlock Text="Group Policy" FontWeight="SemiBold" Foreground="#111827" Margin="0,10,0,0"/>
                        <TextBlock Text="Backs up and restores Local Group Policy with Microsoft's LGPO.exe." Style="{StaticResource PageHint}"/>
                    </StackPanel>
                </Border>
                <Border Style="{StaticResource Card}">
                    <StackPanel>
                        <TextBlock Text="Keyboard" Style="{StaticResource CardTitle}"/>
                        <TextBlock Text="Ctrl+F searches the app list, Esc clears the search, Space or double-click ticks a row." Style="{StaticResource PageHint}" Margin="0,8,0,0"/>
                    </StackPanel>
                </Border>
            </StackPanel>
        </ScrollViewer>
    </Grid>
</Window>
"@

$Reader = (New-Object System.Xml.XmlNodeReader $XAML)
$Window = [Windows.Markup.XamlReader]::Load($Reader)

# Every x:Name in MainWindow.xaml becomes a variable with the same name
$XAML.SelectNodes("//@*[local-name()='Name' and namespace-uri()='http://schemas.microsoft.com/winfx/2006/xaml']") | ForEach-Object {
    $element = $Window.FindName($_.Value)
    if ($element) { Set-Variable -Name $_.Value -Value $element }
}

# Fit small screens (for example 1366 x 768 laptops)
$workArea = [System.Windows.SystemParameters]::WorkArea
if ($Window.Height -gt $workArea.Height) { $Window.Height = [Math]::Max($Window.MinHeight, $workArea.Height - 10) }
if ($Window.Width -gt $workArea.Width) { $Window.Width = [Math]::Max($Window.MinWidth, $workArea.Width - 10) }

if ($IsElevated) {
    # Child windows inherit elevation anyway, so show that honestly
    $ChkRunAsAdmin.IsChecked = $true
    $ChkRunAsAdmin.IsEnabled = $false
    $ChkRunAsAdmin.ToolTip = "This window already runs as administrator, so installs will too."
}

$CmbStatus.ItemsSource = @("All statuses", "Not Installed", "Installed", "Unknown")
$CmbStatus.SelectedIndex = 0

# ==============================================================================
# HELPERS
# ==============================================================================
function Refresh-FilterDropdowns {
    $prevGroup  = $CmbGroup.SelectedItem
    $prevTag    = $CmbTag.SelectedItem
    $prevSource = $CmbSource.SelectedItem

    $groups  = @("All groups") + @($Apps | ForEach-Object { $_.Group } | Select-Object -Unique | Sort-Object)
    $tags    = @("All tags") + @($Apps | ForEach-Object { $_.Tags } | Select-Object -Unique | Sort-Object)
    $sources = @("All sources") + @($Apps | ForEach-Object { $_.ManagerLabel } | Select-Object -Unique | Sort-Object)

    $CmbGroup.ItemsSource = $groups
    $CmbGroup.SelectedItem = if ($groups -contains $prevGroup) { $prevGroup } else { "All groups" }

    $CmbTag.ItemsSource = $tags
    $CmbTag.SelectedItem = if ($tags -contains $prevTag) { $prevTag } else { "All tags" }

    $CmbSource.ItemsSource = $sources
    $CmbSource.SelectedItem = if ($sources -contains $prevSource) { $prevSource } else { "All sources" }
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
[BatchInstallerV22.AppGroup]::SetAllExpanded($true)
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
}

function Update-Status {
    $visible        = @($CollectionView)
    $visibleSel     = @($visible | Where-Object { $_.IsSelected }).Count
    $ticked         = @($Apps | Where-Object { $_.IsSelected })
    $installedCount = @($Apps | Where-Object { $_.InstallStatus -eq "Installed" }).Count

    $TxtStatus.Text = "Showing $($visible.Count) of $($Apps.Count) apps  |  $installedCount installed  |  $($ticked.Count) ticked"
    $BtnInstall.Content = if ($ticked.Count -eq 1) { "Install 1 app" } else { "Install $($ticked.Count) apps" }
    $BtnInstall.IsEnabled = ($ticked.Count -gt 0)
    $BtnExport.IsEnabled  = ($ticked.Count -gt 0)
    $PanelEmpty.Visibility = if ($visible.Count -eq 0) { 'Visible' } else { 'Collapsed' }

    # Second footer line: what the ticked apps need, or a tip
    $chocoCount = @($ticked | Where-Object { $_.ManagerLabel -eq 'Chocolatey' }).Count
    $scoopCount = @($ticked | Where-Object { $_.ManagerLabel -eq 'Scoop' }).Count
    $paidCount  = @($ticked | Where-Object { $_.IsPaid }).Count
    $hintParts = New-Object System.Collections.Generic.List[string]
    if ($chocoCount -gt 0) { $hintParts.Add("$chocoCount Chocolatey app(s) need one admin prompt") }
    if ($scoopCount -gt 0) { $hintParts.Add("$scoopCount Scoop app(s) install for $env:USERNAME") }
    if ($paidCount -gt 0)  { $hintParts.Add("$paidCount app(s) need a license") }
    $TxtSelectionHint.Text = if ($hintParts.Count -gt 0) { ($hintParts -join '  |  ') }
                             else { "Tip: double-click a row or press Space to tick it. Ctrl+F jumps to search." }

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
    $answer = Show-Message -Text "These apps need a license (paid or trial software):`n`n$names`n`nMake sure this PC is covered before you $Action. Continue?" -Title "License Check" -Buttons YesNo -Icon Warning
    return ($answer -eq [System.Windows.MessageBoxResult]::Yes)
}

# --- Package manager chips ----------------------------------------------------
function Set-ManagerChip {
    param($Dot, $StateText, $SetupButton, [bool]$Ready, [bool]$Busy, [string]$Version)
    $conv = New-Object System.Windows.Media.BrushConverter
    if ($Busy) {
        $Dot.Fill = $conv.ConvertFromString('#F59E0B')
        $StateText.Text = 'Installing...'
        $SetupButton.Visibility = 'Collapsed'
    }
    elseif ($Ready) {
        $Dot.Fill = $conv.ConvertFromString('#16A34A')
        $StateText.Text = if ($Version) { "Ready ($Version)" } else { 'Ready' }
        $SetupButton.Visibility = 'Collapsed'
    }
    else {
        $Dot.Fill = $conv.ConvertFromString('#9CA3AF')
        $StateText.Text = 'Not installed'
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
        Show-Message -Text "Another package manager is being installed. Please wait until that window closes." -Title "Setup In Progress" | Out-Null
        return
    }

    switch ($Which) {
        'winget' {
            $question = "Install winget (App Installer) for ${env:USERNAME}?`n`nA PowerShell window downloads it from Microsoft and installs it."
            $code = "$BootstrapWingetCode`r`n`$ok = Ensure-WingetInstalled"
            $elevate = $false
        }
        'choco' {
            $question = "Install Chocolatey on this PC?`n`nA new administrator PowerShell window runs Chocolatey's official installer from community.chocolatey.org. Windows asks for admin rights first."
            $code = "$BootstrapChocoCode`r`n`$ok = Ensure-ChocoInstalled"
            $elevate = -not $IsElevated
        }
        'scoop' {
            $question = "Install Scoop for ${env:USERNAME}?`n`nA PowerShell window runs Scoop's official installer from get.scoop.sh. If this user's PowerShell execution policy blocks scripts, it is set to RemoteSigned for this user only, as Scoop requires."
            if ($IsElevated) {
                $question += "`n`nThis window runs as administrator, so Scoop is installed with -RunAsAdmin into the profile of the account that approved it. Scoop recommends a normal (not elevated) window instead."
            }
            $code = "$BootstrapScoopCode`r`n`$ok = Ensure-ScoopInstalled"
            $elevate = $false
        }
    }
    $answer = Show-Message -Text $question -Title "Install package manager" -Buttons YesNo -Icon Question
    if ($answer -ne [System.Windows.MessageBoxResult]::Yes) { return }

    # Close by itself when it worked; stay open on errors so they can be read
    $code += "`r`nif (`$ok) { Write-Host 'Done. This window closes in 5 seconds.' -ForegroundColor Green; Start-Sleep -Seconds 5 }"
    $code += "`r`nelse { Read-Host 'Setup did not finish. Press Enter to close this window' }"
    $setupFile = Join-Path $env:TEMP ("BatchInstaller_setup_{0}_{1}.ps1" -f $Which, [guid]::NewGuid().ToString('N'))
    Set-Content -LiteralPath $setupFile -Value $code -Encoding UTF8

    $psArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$setupFile`"")
    try {
        $proc = if ($elevate) { Start-Process powershell.exe -ArgumentList $psArgs -Verb RunAs -PassThru -ErrorAction Stop }
                else { Start-Process powershell.exe -ArgumentList $psArgs -PassThru -ErrorAction Stop }
    }
    catch {
        Remove-Item -LiteralPath $setupFile -Force -ErrorAction SilentlyContinue
        Show-Message -Text "The setup window did not start:`n$($_.Exception.Message)" -Title "Setup Not Started" -Icon Warning | Out-Null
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
    $BtnRefreshInstalled.Content = "Checking..."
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
        $BtnRefreshInstalled.Content = "Refresh status"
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
        Show-Message -Text "Still checking which apps are installed. Please try the preset again when the check finishes." -Title "Check In Progress" | Out-Null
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
        Show-Message -Text "All $skippedCount application(s) in the '$($preset.Label)' preset are already installed on this PC." -Title "Preset Already Installed" | Out-Null
    }
}

$chipStyle = $Window.FindResource('BtnChip')
foreach ($preset in $PresetProfiles.Values) {
    $btn = New-Object System.Windows.Controls.Button
    $btn.Style   = $chipStyle
    $btn.Content = "$($preset.Label)  ($($preset.Ids.Count))"
    $btn.Tag     = $preset.Key
    $btn.ToolTip = "Tick the $($preset.Ids.Count) app(s) in this preset (replaces your current ticks)"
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
    if ($selectedGroup -and $selectedGroup -ne "All groups" -and $item.Group -ne $selectedGroup) { return $false }
    if ($selectedTag -and $selectedTag -ne "All tags" -and ($item.Tags -notcontains $selectedTag)) { return $false }
    if ($selectedStatus -and $selectedStatus -ne "All statuses" -and $item.InstallStatus -ne $selectedStatus) { return $false }
    if ($selectedSource -and $selectedSource -ne "All sources" -and $item.ManagerLabel -ne $selectedSource) { return $false }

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

# ==============================================================================
# EVENT HANDLERS
# ==============================================================================

# Search waits 200 ms after the last key press before filtering
$SearchTimer = New-Object System.Windows.Threading.DispatcherTimer
$SearchTimer.Interval = [TimeSpan]::FromMilliseconds(200)
$SearchTimer.Add_Tick({
    $SearchTimer.Stop()
    $CollectionView.Refresh()
    Update-Status
})
$TxtSearch.Add_TextChanged({
    $TxtSearchHint.Visibility = if ([string]::IsNullOrEmpty($TxtSearch.Text)) { 'Visible' } else { 'Collapsed' }
    $SearchTimer.Stop(); $SearchTimer.Start()
})
$TxtSearch.Add_KeyDown({
    param($sender, $e)
    if ($e.Key -eq [System.Windows.Input.Key]::Escape) { $TxtSearch.Text = ""; $e.Handled = $true }
    elseif ($e.Key -eq [System.Windows.Input.Key]::Down) { $GridApps.Focus() | Out-Null; $e.Handled = $true }
})

$CmbGroup.Add_SelectionChanged({ $CollectionView.Refresh(); Update-Status })
$CmbTag.Add_SelectionChanged({ $CollectionView.Refresh(); Update-Status })
$CmbStatus.Add_SelectionChanged({ $CollectionView.Refresh(); Update-Status })
$CmbSource.Add_SelectionChanged({ $CollectionView.Refresh(); Update-Status })
$ChkSelectedOnly.Add_Checked({ $CollectionView.Refresh(); Update-Status })
$ChkSelectedOnly.Add_Unchecked({ $CollectionView.Refresh(); Update-Status })

$BtnReset.Add_Click({ Reset-Filters })
$BtnRefreshInstalled.Add_Click({ Start-InstalledAppsScan })
$BtnSetupWinget.Add_Click({ Start-ManagerSetup -Which 'winget' })
$BtnSetupChoco.Add_Click({ Start-ManagerSetup -Which 'choco' })
$BtnSetupScoop.Add_Click({ Start-ManagerSetup -Which 'scoop' })

$BtnSelectVisible.Add_Click({
    foreach ($item in $CollectionView) { $item.IsSelected = $true }
    Update-Status
})

if ($ChkHeaderSelect) { $ChkHeaderSelect.Add_Click({
    if ($State.UpdatingHeader) { return }
    # From "none" or "some ticked" a click ticks all visible rows; from "all" it clears them
    $selectAll = [bool]$ChkHeaderSelect.IsChecked
    foreach ($item in $CollectionView) { $item.IsSelected = $selectAll }
    Update-Status
}) }

$BtnDeselectAll.Add_Click({
    foreach ($item in $Apps) { $item.IsSelected = $false }
    if ($ChkSelectedOnly.IsChecked) { $CollectionView.Refresh() }
    Update-Status
})

# Row checkboxes
$GridApps.AddHandler([System.Windows.Controls.Primitives.ToggleButton]::CheckedEvent, [System.Windows.RoutedEventHandler]{ Update-Status })
$GridApps.AddHandler([System.Windows.Controls.Primitives.ToggleButton]::UncheckedEvent, [System.Windows.RoutedEventHandler]{ Update-Status })

# Group header tick box: ticks every shown app of the group, or unticks them when all are ticked
$GridApps.AddHandler([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent, [System.Windows.RoutedEventHandler]{
    param($sender, $e)
    $box = $e.OriginalSource
    if (-not ($box -is [System.Windows.Controls.CheckBox])) { return }
    $viewGroup = $box.DataContext
    if (-not ($viewGroup -is [System.Windows.Data.CollectionViewGroup])) { return }
    $groupItems = @($viewGroup.Items)
    $tickGroup = @($groupItems | Where-Object { -not $_.IsSelected }).Count -gt 0
    foreach ($groupApp in $groupItems) { $groupApp.IsSelected = $tickGroup }
    if ($ChkSelectedOnly.IsChecked) { $CollectionView.Refresh() }
    Update-Status
    $e.Handled = $true
})

if ($BtnExpandGroups) { $BtnExpandGroups.Add_Click({ [BatchInstallerV22.AppGroup]::SetAllExpanded($true) }) }
if ($BtnCollapseGroups) { $BtnCollapseGroups.Add_Click({ [BatchInstallerV22.AppGroup]::SetAllExpanded($false) }) }

# Column sort: sort inside each group and keep the groups in A-Z order
$GridApps.Add_Sorting({
    param($sender, $e)
    $e.Handled = $true
    $sortColumn = $e.Column
    if ([string]::IsNullOrEmpty($sortColumn.SortMemberPath)) { return }
    $newDirection = if ($sortColumn.SortDirection -eq [System.ComponentModel.ListSortDirection]::Ascending) {
        [System.ComponentModel.ListSortDirection]::Descending
    } else { [System.ComponentModel.ListSortDirection]::Ascending }
    foreach ($otherColumn in $GridApps.Columns) { if ($otherColumn -ne $sortColumn) { $otherColumn.SortDirection = $null } }
    Set-AppSort -Property $sortColumn.SortMemberPath -Direction $newDirection
    $sortColumn.SortDirection = $newDirection
})

# Double-click a row (not the header or the checkbox) to tick it
$GridApps.Add_MouseDoubleClick({
    param($sender, $e)
    $source = $e.OriginalSource
    if (Get-VisualAncestor -Start $source -Type ([System.Windows.Controls.Primitives.ToggleButton])) { return }
    if (-not (Get-VisualAncestor -Start $source -Type ([System.Windows.Controls.DataGridRow]))) { return }
    Switch-CurrentRow
    $e.Handled = $true
})

# Space ticks the current row
$GridApps.Add_PreviewKeyDown({
    param($sender, $e)
    # Only on rows: Space on a group header opens, closes or ticks the group as usual
    if ($e.Key -ne [System.Windows.Input.Key]::Space) { return }
    if (-not (Get-VisualAncestor -Start $e.OriginalSource -Type ([System.Windows.Controls.DataGridRow]))) { return }
    Switch-CurrentRow
    $e.Handled = $true
})

# Ctrl+F jumps to the search box
$Window.Add_PreviewKeyDown({
    param($sender, $e)
    $ctrl = ([System.Windows.Input.Keyboard]::Modifiers -band [System.Windows.Input.ModifierKeys]::Control) -ne 0
    if ($ctrl -and $e.Key -eq [System.Windows.Input.Key]::F) {
        $NavApps.IsChecked = $true
        $TxtSearch.Focus() | Out-Null
        $TxtSearch.SelectAll()
        $e.Handled = $true
    }
})

$BtnImport.Add_Click({
    $openDialog = New-Object Microsoft.Win32.OpenFileDialog
    $openDialog.Title  = "Select UniGetUI JSON Export File"
    $openDialog.Filter = "UniGetUI lists (*.json;*.ubundle)|*.json;*.ubundle|All Files (*.*)|*.*"
    if ($openDialog.ShowDialog() -ne $true) { return }

    try {
        $rawJson = Get-Content -LiteralPath $openDialog.FileName -Raw -Encoding UTF8 | ConvertFrom-Json
        if (-not $rawJson.packages) { throw "The selected JSON file does not contain a valid 'packages' array." }

        # Validate every entry BEFORE touching the current list
        $parsed  = New-Object System.Collections.Generic.List[object]
        $skipped = New-Object System.Collections.Generic.List[string]
        foreach ($pkg in @($rawJson.packages)) {
            $pkgId = [string]$pkg.Id
            $pkgManager = if ($pkg.ManagerName) { ([string]$pkg.ManagerName).ToLowerInvariant() } else { "winget" }
            if (-not (Test-PackageIdSafe $pkgId)) {
                $skipped.Add($(if ([string]::IsNullOrWhiteSpace($pkgId)) { "<missing Id>" } else { $pkgId }))
                continue
            }
            if (@('winget', 'pip', 'choco', 'chocolatey', 'scoop') -notcontains $pkgManager) {
                $skipped.Add("$pkgId (manager '$($pkg.ManagerName)' is not supported)")
                continue
            }
            $parsed.Add([PSCustomObject]@{
                Id      = $pkgId
                Name    = [string]$pkg.Name
                Manager = $pkgManager
                Source  = $(if ($pkg.Source) { [string]$pkg.Source } else { $pkgManager })
            })
        }
        if ($parsed.Count -eq 0) { throw "No package in the file can be used ($($skipped.Count) skipped)." }

        $modeChoice = Show-Message -Text "Found $($parsed.Count) usable package(s) in the file ($($skipped.Count) skipped).`n`n- Yes: REPLACE the current list and tick the imported apps.`n- No: ADD new packages to the current list and tick them.`n- Cancel: do nothing." -Title "Import Mode" -Buttons YesNoCancel -Icon Question
        if ($modeChoice -eq [System.Windows.MessageBoxResult]::Cancel) { return }

        if ($modeChoice -eq [System.Windows.MessageBoxResult]::Yes) { $Apps.Clear() }

        $existingIds = @{}
        foreach ($existing in $Apps) { $existingIds[$existing.Id.ToLowerInvariant()] = $existing }
        foreach ($p in $parsed) {
            $key = $p.Id.ToLowerInvariant()
            if ($existingIds.ContainsKey($key)) { $existingIds[$key].IsSelected = $true; continue }
            $newApp = New-AppViewModel -Id $p.Id -Name $p.Name -Manager $p.Manager -Source $p.Source -IsSelected $true -Lookup $CatalogLookup
            $Apps.Add($newApp)
            $existingIds[$key] = $newApp   # also handles duplicate IDs inside the same file
        }

        Refresh-FilterDropdowns
        $CollectionView.Refresh()
        Update-Status
        Start-InstalledAppsScan

        if ($skipped.Count -gt 0) {
            $preview = ($skipped | Select-Object -First 12) -join "`n"
            Show-Message -Text "$($skipped.Count) package(s) were skipped (Id missing, characters that are not allowed, or a package manager this tool does not use):`n`n$preview" -Title "Some Packages Skipped" -Icon Warning | Out-Null
        }
    }
    catch {
        Show-Message -Text "Failed to import the file:`n$($_.Exception.Message)" -Title "Import Error" -Icon Error | Out-Null
    }
})

$BtnExport.Add_Click({
    $selectedApps = @($Apps | Where-Object { $_.IsSelected })
    if ($selectedApps.Count -eq 0) { return }

    $saveDialog = New-Object Microsoft.Win32.SaveFileDialog
    $saveDialog.Title    = "Export Ticked Applications ($($selectedApps.Count) apps)"
    $saveDialog.Filter   = "UniGetUI Export JSON (*.json)|*.json|Standalone Install Script (*.ps1)|*.ps1"
    $saveDialog.FileName = "Selected-Apps-$(Get-Date -Format 'yyyyMMdd')"
    if ($saveDialog.ShowDialog() -ne $true) { return }

    $filePath = $saveDialog.FileName
    $ext = [System.IO.Path]::GetExtension($filePath).ToLowerInvariant()
    try {
        if ($ext -eq ".json") {
            $pkgList = New-Object System.Collections.Generic.List[object]
            foreach ($app in $selectedApps) {
                $pkgList.Add([ordered]@{
                    Id          = $app.Id
                    Name        = $app.Name
                    Version     = $(if ($app.InstalledVersion) { $app.InstalledVersion } else { $app.PinVersion })
                    Source      = $app.Source
                    ManagerName = $app.Manager
                })
            }
            $exportObject = [ordered]@{ export_version = 3; packages = $pkgList.ToArray() }
            $exportObject | ConvertTo-Json -Depth 5 | Out-File -FilePath $filePath -Encoding UTF8
        }
        elseif ($ext -eq ".ps1") {
            if (-not (Confirm-PaidApps -SelectedApps $selectedApps -Action "export them")) { return }
            Get-InstallScriptContent -SelectedList $selectedApps -Silent | Out-File -FilePath $filePath -Encoding UTF8
        }
        Show-Message -Text "Exported $($selectedApps.Count) application(s) to:`n$filePath" -Title "Export Complete" | Out-Null
    }
    catch {
        Show-Message -Text "Export failed:`n$($_.Exception.Message)" -Title "Export Error" -Icon Error | Out-Null
    }
})

$BtnInstall.Add_Click({
    $selectedApps = @($Apps | Where-Object { $_.IsSelected })
    if ($selectedApps.Count -eq 0) { return }

    $runAsAdmin = [bool]$ChkRunAsAdmin.IsChecked -and -not $IsElevated
    $mode = if ($runAsAdmin -or $IsElevated) { "as administrator" } else { "as $env:USERNAME" }
    $chocoTicked = @($selectedApps | Where-Object { $_.ManagerLabel -eq 'Chocolatey' }).Count
    $scoopTicked = @($selectedApps | Where-Object { $_.ManagerLabel -eq 'Scoop' }).Count

    $confirmText = "Install $($selectedApps.Count) app(s) in a new PowerShell window, ${mode}?"
    if ($chocoTicked -gt 0) {
        $confirmText += "`n`n- $chocoTicked app(s) use Chocolatey. They install together in one administrator window"
        if (-not (Test-ChocoAvailable)) { $confirmText += ", after Chocolatey itself is installed" }
        $confirmText += "."
    }
    if ($scoopTicked -gt 0) {
        $scoopUser = if ($runAsAdmin -or $IsElevated) { "the administrator account" } else { $env:USERNAME }
        $confirmText += "`n`n- $scoopTicked app(s) use Scoop and install for $scoopUser"
        if (-not (Test-ScoopAvailable)) { $confirmText += ", after Scoop itself is installed" }
        $confirmText += "."
    }
    $confirm = Show-Message -Text $confirmText -Title "Confirm Installation" -Buttons YesNo -Icon Question
    if ($confirm -ne [System.Windows.MessageBoxResult]::Yes) { return }
    if (-not (Confirm-PaidApps -SelectedApps $selectedApps -Action "install them")) { return }

    $tempScript = Join-Path $env:TEMP ("Run-BatchInstall_{0}.ps1" -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
    Get-InstallScriptContent -SelectedList $selectedApps | Out-File -FilePath $tempScript -Encoding UTF8

    $psArgs = @('-NoProfile', '-NoExit', '-ExecutionPolicy', 'Bypass', '-File', "`"$tempScript`"")
    try {
        if ($runAsAdmin) { Start-Process powershell.exe -ArgumentList $psArgs -Verb RunAs -ErrorAction Stop }
        else { Start-Process powershell.exe -ArgumentList $psArgs -ErrorAction Stop }
    }
    catch {
        # Most often: the admin prompt was cancelled
        Show-Message -Text "The install window did not start:`n$($_.Exception.Message)" -Title "Install Not Started" -Icon Warning | Out-Null
    }
})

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
        Set-Content -LiteralPath $PolicyState.ScriptFile -Value $PolicyWorkerCode -Encoding UTF8 -ErrorAction Stop
        $psArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$($PolicyState.ScriptFile)`"", '-JobPath', "`"$($PolicyState.JobFile)`"")
        $PolicyState.Process = Start-Process powershell.exe -ArgumentList $psArgs -Verb RunAs -PassThru -ErrorAction Stop
    }
    catch {
        $PolicyState.Process = $null
        Remove-Item -LiteralPath $PolicyState.JobFile, $PolicyState.ScriptFile -Force -ErrorAction SilentlyContinue
        $TxtPolicyStatus.Text = "Nothing was changed: $($_.Exception.Message)"
        return
    }
    $TxtPolicyStatus.Text = 'Working in the administrator window...'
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
        if (-not $outcome) { $TxtPolicyStatus.Text = 'The administrator window closed before it finished. Check the newest backup in the list.' }
        else {
            $TxtPolicyStatus.Text = $outcome.Message
            if ($outcome.Ok) { $TxtPolicyDescription.Text = '' }
            else { Show-Message -Text $outcome.Message -Title "Group Policy" -Icon Error | Out-Null }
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
    $text = "Restore this backup?`n`n$label`n`nThe current policy is backed up first, so you can go back.`n`n"
    $text += if ($exact) { 'Administrative Templates settings that are not in the backup are removed.' } else { 'Policies added after the backup stay.' }
    if ($row.Computer -and $row.Computer -ne $env:COMPUTERNAME) { $text += "`n`nThis backup was made on another computer ($($row.Computer)). Its security options, such as who may sign in, will apply here." }
    $text += "`n`nSome settings need a sign-out or restart. On a work PC, company policy still wins over local policy."
    if ((Show-Message -Text $text -Title "Restore Group Policy" -Buttons YesNo -Icon Warning) -ne [System.Windows.MessageBoxResult]::Yes) { return }
    Start-PolicyWorker -Work @{ Action = 'restore'; Description = $label; GpoFolder = $row.GpoFolder; Exact = $exact }
})

$BtnPolicyFolder.Add_Click({
    if (Test-Path -LiteralPath $Settings.PolicyFolder) { Start-Process explorer.exe -ArgumentList "`"$($Settings.PolicyFolder)`"" }
    else { $TxtPolicyStatus.Text = 'The folder is created with the first backup.' }
})

$BtnLgpoBrowse.Add_Click({
    $lgpoDialog = New-Object Microsoft.Win32.OpenFileDialog
    $lgpoDialog.Title  = 'Choose LGPO.exe'
    $lgpoDialog.Filter = 'LGPO.exe|LGPO.exe|Programs (*.exe)|*.exe'
    if ($lgpoDialog.ShowDialog() -ne $true) { return }
    if (-not (Test-LgpoFile $lgpoDialog.FileName)) {
        Show-Message -Text "This file has no valid Microsoft signature, so Winsoft will not run it as administrator." -Title "LGPO.exe" -Icon Warning | Out-Null
        return
    }
    $Settings.LgpoPath = $lgpoDialog.FileName
    $PolicyState.Lgpo = $null
    Update-Settings
    Update-PolicyPage
})

$BtnLgpoDownload.Add_Click({
    $BtnLgpoDownload.IsEnabled = $false
    $BtnLgpoDownload.Content = 'Installing...'
    $lgpoJob = @{
        Winget = [string](Get-WingetPath); PackageId = $LgpoWingetId; Finder = ${function:Find-WingetLgpo}.ToString()
        Url = $LgpoDownloadUrl; Target = $LgpoDefaultPath
    }
    Start-BackgroundJob -Script $LgpoSetupScript -Job $lgpoJob -OnDone {
        param($lgpoSource, $setupError)
        $BtnLgpoDownload.IsEnabled = $true
        $BtnLgpoDownload.Content = 'Install LGPO'
        $PolicyState.Lgpo = $null
        Update-PolicyPage
        if (-not $setupError) {
            $TxtPolicyStatus.Text = if ($lgpoSource -eq 'winget') { 'LGPO.exe is ready, installed with winget.' } else { 'LGPO.exe is ready, downloaded from Microsoft.' }
            if ($lgpoSource -eq 'winget') { Start-InstalledAppsScan }    # shows it as installed in the app list
            return
        }
        $answer = Show-Message -Text "LGPO could not be installed:`n$setupError`n`nOpen Microsoft's download page? Tick LGPO.zip there, unpack it, then use `"I have it...`"." -Title "LGPO.exe" -Buttons YesNo -Icon Warning
        if ($answer -eq [System.Windows.MessageBoxResult]::Yes) { Start-Process $LgpoDownloadPage }
    }
})
# ==============================================================================
# PAGE: Settings
# ==============================================================================

foreach ($radio in @($RadSmart, $RadRecycle, $RadPermanent)) {
    $radio.IsChecked = ($radio.Tag -eq $Settings.DeleteMode)
    # Added after the start value is set, so opening the window does not write the file
    $radio.Add_Checked({ $Settings.DeleteMode = [string]$this.Tag; Update-Settings })
}

$AgeChoices = @(0, 7, 14, 30, 60, 90, 180, 365)
if ($AgeChoices -notcontains $Settings.MinAgeDays) { $AgeChoices = @($AgeChoices + $Settings.MinAgeDays | Sort-Object) }
$CmbMinAge.ItemsSource = @($AgeChoices | ForEach-Object { "$_ days" })
$CmbMinAge.SelectedIndex = [array]::IndexOf($AgeChoices, $Settings.MinAgeDays)
$CmbMinAge.Add_SelectionChanged({ $Settings.MinAgeDays = $AgeChoices[$CmbMinAge.SelectedIndex]; Update-Settings })

function Update-ProjectList { $LstProjects.ItemsSource = @(Get-ProjectFolders) }
Update-ProjectList
$LstProjects.Add_SelectionChanged({ $BtnProjectRemove.IsEnabled = ($null -ne $LstProjects.SelectedItem) })

$BtnProjectAdd.Add_Click({
    $folder = Select-Folder -Description 'Choose a folder that holds your projects'
    if (-not $folder) { return }
    if (@(Get-ProjectFolders) -contains $folder) { return }
    $Settings.ProjectFolders = [string[]]@(@(Get-ProjectFolders) + $folder)
    Update-Settings
    Update-ProjectList
})
$BtnProjectRemove.Add_Click({
    $gone = [string]$LstProjects.SelectedItem
    $Settings.ProjectFolders = [string[]]@(Get-ProjectFolders | Where-Object { $_ -ne $gone })
    Update-Settings
    Update-ProjectList
})

$TxtPolicyFolder.Text = $Settings.PolicyFolder
$BtnPolicyFolderChange.Add_Click({
    $folder = Select-Folder -Description 'Choose where Group Policy backups are kept' -Start $Settings.PolicyFolder
    if (-not $folder) { return }
    $Settings.PolicyFolder = $folder
    $TxtPolicyFolder.Text = $folder
    Update-Settings
})
# ==============================================================================
# PAGES: This PC and About
# ==============================================================================

$SpecState = @{ Busy = $false; Sections = $null }

function Update-SpecPage {
    # The first visit reads the specs; later visits show the same result until Refresh
    param([switch]$Force)
    if ($SpecState.Busy -or ($SpecState.Sections -and -not $Force)) { return }
    $SpecState.Busy = $true
    $BtnSpecRefresh.IsEnabled = $false
    $BtnSpecCopy.IsEnabled = $false
    $TxtSpecStatus.Text = 'Reading the specs of this PC...'
    Start-BackgroundJob -Script $SpecScanScript -Job @{} -OnDone {
        param($specResult, $specError)
        $SpecState.Busy = $false
        $BtnSpecRefresh.IsEnabled = $true
        if ($specError -or -not $specResult) {
            $BtnSpecCopy.IsEnabled = [bool]$SpecState.Sections
            $TxtSpecStatus.Text = "The specs could not be read: $specError"
            return
        }
        $SpecState.Sections = @($specResult.Sections)
        $ListSpecLeft.ItemsSource  = [object[]]@($SpecState.Sections | Where-Object { $_.Column -eq 0 })
        $ListSpecRight.ItemsSource = [object[]]@($SpecState.Sections | Where-Object { $_.Column -eq 1 })
        $BtnSpecCopy.IsEnabled = $true
        $TxtSpecStatus.Text = "Read at $($specResult.Time.ToString('HH:mm')). Nothing is sent anywhere."
    }
}

$BtnSpecRefresh.Add_Click({ Update-SpecPage -Force })
$BtnSpecCopy.Add_Click({
    $specText = ConvertTo-SpecText -Sections $SpecState.Sections -IncludePrivate:([bool]$ChkSpecPrivate.IsChecked)
    # Another program can hold the clipboard open for a moment
    try { [System.Windows.Clipboard]::SetDataObject($specText, $true) }
    catch { $TxtSpecStatus.Text = 'The clipboard is in use by another program. Try again.'; return }
    $TxtSpecStatus.Text = if ($ChkSpecPrivate.IsChecked) { 'Copied, with serial number and network addresses.' } else { 'Copied, without serial number and network addresses.' }
})

function Update-AboutPage {
    # Uses the last scan result, so the UI thread never waits on a package manager
    $scan = $State.LastScan
    $wingetStatus = if ($scan -and $scan.WingetAvailable) {
        if ($scan.WingetVersion) { "Installed ($($scan.WingetVersion))" } else { "Installed" }
    } elseif (Test-WingetAvailable) { "Installed (version not read yet)" } else { "Not installed" }
    $chocoStatus = if (Test-ChocoAvailable) {
        if ($scan -and $scan.ChocoVersion) { "Installed (v$($scan.ChocoVersion), $($scan.ChocoIds.Count) packages)" } else { "Installed" }
    } else { "Not installed" }
    $scoopStatus = if (Test-ScoopAvailable) {
        if ($scan -and $scan.ScoopVersion) { "Installed (v$($scan.ScoopVersion), $($scan.ScoopIds.Count) apps)" } else { "Installed" }
    } else { "Not installed" }
    $groupCount     = @($Apps | ForEach-Object { $_.Group } | Select-Object -Unique).Count
    $installedCount = @($Apps | Where-Object { $_.InstallStatus -eq "Installed" }).Count

    $ListAbout.ItemsSource = [object[]]@(
        [PSCustomObject]@{ Label = 'Version'; Value = "$ScriptVersion ($ScriptReleaseDate)" }
        [PSCustomObject]@{ Label = 'Author'; Value = $ScriptAuthor }
        [PSCustomObject]@{ Label = 'License'; Value = 'MIT' }
        [PSCustomObject]@{ Label = 'Runs on'; Value = "PowerShell $($PSVersionTable.PSVersion), as $(if ($IsElevated) { 'administrator' } else { 'standard user' })" }
        [PSCustomObject]@{ Label = 'App list'; Value = "$($Apps.Count) apps in $groupCount groups, $installedCount installed on this PC`nFrom: $CatalogLabel" }
        [PSCustomObject]@{ Label = 'winget'; Value = $wingetStatus }
        [PSCustomObject]@{ Label = 'Chocolatey'; Value = $chocoStatus }
        [PSCustomObject]@{ Label = 'Scoop'; Value = $scoopStatus }
        [PSCustomObject]@{ Label = 'Settings file'; Value = $(if (Test-Path -LiteralPath $SettingsPath) { $SettingsPath } else { "$SettingsPath`nNot created yet: all settings are at their defaults" }) }
    )
}

$BtnAboutGitHub.Add_Click({ Start-Process $ScriptRepoUrl })
$BtnAboutIssues.Add_Click({ Start-Process "$ScriptRepoUrl/issues" })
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
}

& $BatchInstallerMain -CatalogPath $CatalogPath -ValidateCatalog:([bool]$ValidateCatalog)
