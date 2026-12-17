<#
.SYNOPSIS
Windows Software Batch Installer v2.1.1 - single-file edition for irm | iex.

.DESCRIPTION
Pick apps in a GUI and install them with winget, pip, Chocolatey or Scoop. Everything is in
this one file, including the app catalog, so it can run straight from a URL.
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
$ScriptVersion     = "2.1.1"
$ScriptReleaseDate = "2026-12-12"
$ScriptAuthor      = "Nam Hoang"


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
# ViewModel.ps1 - row objects for the DataGrid
# AppItem raises PropertyChanged, so the grid updates by itself.
# The class name carries the version: a PowerShell session cannot reload a changed type.
# ==============================================================================

if (-not ('BatchInstallerV21.AppItem' -as [type])) {
    Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.ComponentModel;

namespace BatchInstallerV21
{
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
        public string Group { get; set; }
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

    $item = New-Object BatchInstallerV21.AppItem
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
$Apps = New-Object 'System.Collections.ObjectModel.ObservableCollection[BatchInstallerV21.AppItem]'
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
        Title="$ScriptName v$ScriptVersion" Height="800" Width="1260" MinHeight="560" MinWidth="980"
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
    </Window.Resources>

    <Grid Margin="16,14,16,14">
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>

        <!-- 0. Header -->
        <Grid Grid.Row="0" Margin="0,0,0,12">
            <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="Auto"/>
            </Grid.ColumnDefinitions>
            <StackPanel Grid.Column="0">
                <StackPanel Orientation="Horizontal">
                    <TextBlock Text="$ScriptName" FontSize="21" FontWeight="Bold" Foreground="#111827"/>
                    <Border Background="#DBEAFE" CornerRadius="10" Padding="8,1" Margin="10,0,0,0" VerticalAlignment="Center">
                        <TextBlock Text="v$ScriptVersion" FontSize="11" FontWeight="Bold" Foreground="#1D4ED8"/>
                    </Border>
                </StackPanel>
                <TextBlock Text="Tick the apps you want, then press Install. The Status column shows what is already on this PC."
                           FontSize="12.5" Foreground="#6B7280" Margin="0,3,0,0"/>
            </StackPanel>
            <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
                <Button x:Name="BtnRefreshInstalled" Style="{StaticResource Btn}" Content="Refresh status" Margin="0,0,8,0"
                        ToolTip="Check again which apps are installed"/>
                <Button x:Name="BtnImport" Style="{StaticResource Btn}" Content="Import list..." Margin="0,0,8,0"
                        ToolTip="Load a UniGetUI export (.json) and tick its apps"/>
                <Button x:Name="BtnAbout" Style="{StaticResource Btn}" Content="About"/>
            </StackPanel>
        </Grid>

        <!-- 1. Package managers -->
        <Border Grid.Row="1" Background="White" CornerRadius="8" Padding="12,8" BorderBrush="#E5E7EB" BorderThickness="1" Margin="0,0,0,10">
            <Grid>
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="*"/>
                </Grid.ColumnDefinitions>
                <TextBlock Grid.Column="0" Text="Package managers" FontSize="12" FontWeight="Bold" Foreground="#374151" VerticalAlignment="Center" Margin="0,0,14,0"/>
                <StackPanel Grid.Column="1" Orientation="Horizontal">
                    <Border CornerRadius="14" Background="#F9FAFB" BorderBrush="#E5E7EB" BorderThickness="1" Padding="10,3" Margin="0,0,8,0">
                        <StackPanel Orientation="Horizontal">
                            <Ellipse x:Name="DotWinget" Width="8" Height="8" Fill="#9CA3AF" VerticalAlignment="Center" Margin="0,0,7,0"/>
                            <TextBlock Text="winget" FontWeight="SemiBold" Foreground="#111827" VerticalAlignment="Center"/>
                            <TextBlock x:Name="TxtWingetState" Text="Checking..." Foreground="#6B7280" FontSize="12" VerticalAlignment="Center" Margin="6,0,0,0"/>
                            <Button x:Name="BtnSetupWinget" Style="{StaticResource BtnSmall}" Content="Install" Height="22" Margin="8,0,0,0" Visibility="Collapsed"
                                    ToolTip="Install winget (App Installer) for this user"/>
                        </StackPanel>
                    </Border>
                    <Border CornerRadius="14" Background="#F9FAFB" BorderBrush="#E5E7EB" BorderThickness="1" Padding="10,3" Margin="0,0,8,0">
                        <StackPanel Orientation="Horizontal">
                            <Ellipse x:Name="DotChoco" Width="8" Height="8" Fill="#9CA3AF" VerticalAlignment="Center" Margin="0,0,7,0"/>
                            <TextBlock Text="Chocolatey" FontWeight="SemiBold" Foreground="#111827" VerticalAlignment="Center"/>
                            <TextBlock x:Name="TxtChocoState" Text="Checking..." Foreground="#6B7280" FontSize="12" VerticalAlignment="Center" Margin="6,0,0,0"/>
                            <Button x:Name="BtnSetupChoco" Style="{StaticResource BtnSmall}" Content="Install" Height="22" Margin="8,0,0,0" Visibility="Collapsed"
                                    ToolTip="Install Chocolatey with its official installer (needs an admin prompt)"/>
                        </StackPanel>
                    </Border>
                    <Border CornerRadius="14" Background="#F9FAFB" BorderBrush="#E5E7EB" BorderThickness="1" Padding="10,3">
                        <StackPanel Orientation="Horizontal">
                            <Ellipse x:Name="DotScoop" Width="8" Height="8" Fill="#9CA3AF" VerticalAlignment="Center" Margin="0,0,7,0"/>
                            <TextBlock Text="Scoop" FontWeight="SemiBold" Foreground="#111827" VerticalAlignment="Center"/>
                            <TextBlock x:Name="TxtScoopState" Text="Checking..." Foreground="#6B7280" FontSize="12" VerticalAlignment="Center" Margin="6,0,0,0"/>
                            <Button x:Name="BtnSetupScoop" Style="{StaticResource BtnSmall}" Content="Install" Height="22" Margin="8,0,0,0" Visibility="Collapsed"
                                    ToolTip="Install Scoop for the current user with its official installer"/>
                        </StackPanel>
                    </Border>
                </StackPanel>
                <TextBlock Grid.Column="2" Text="Chocolatey and Scoop are only needed for apps from those sources. Install also sets them up when needed."
                           FontSize="11.5" Foreground="#9CA3AF" VerticalAlignment="Center" HorizontalAlignment="Right" TextTrimming="CharacterEllipsis" Margin="12,0,0,0"/>
            </Grid>
        </Border>

        <!-- 2. Search and filters -->
        <Border Grid.Row="2" Background="White" CornerRadius="8" Padding="10" BorderBrush="#E5E7EB" BorderThickness="1" Margin="0,0,0,10">
            <Grid>
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="*" MinWidth="200"/>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>
                <Grid Grid.Column="0">
                    <TextBox x:Name="TxtSearch" Height="34" Padding="8,0" VerticalContentAlignment="Center" BorderBrush="#D1D5DB"
                             ToolTip="Search by name, package ID, group or tag (Ctrl+F). Esc clears."/>
                    <TextBlock x:Name="TxtSearchHint" Text="Search apps by name, ID, group or tag   (Ctrl+F)" Foreground="#9CA3AF"
                               VerticalAlignment="Center" Margin="11,0,0,0" IsHitTestVisible="False"/>
                </Grid>
                <ComboBox x:Name="CmbGroup"  Grid.Column="1" Width="190" Margin="8,0,0,0" ToolTip="Show one group"/>
                <ComboBox x:Name="CmbTag"    Grid.Column="2" Width="140" Margin="8,0,0,0" ToolTip="Show one tag"/>
                <ComboBox x:Name="CmbStatus" Grid.Column="3" Width="130" Margin="8,0,0,0" ToolTip="Show installed or not installed apps"/>
                <ComboBox x:Name="CmbSource" Grid.Column="4" Width="140" Margin="8,0,0,0" ToolTip="Show apps from one package manager"/>
                <CheckBox x:Name="ChkSelectedOnly" Grid.Column="5" Content="Ticked only" VerticalAlignment="Center" Margin="12,0,0,0"
                          Foreground="#374151" ToolTip="Show only the apps you have ticked"/>
                <Button x:Name="BtnReset" Grid.Column="6" Style="{StaticResource Btn}" Content="Clear filters" Margin="12,0,0,0"/>
            </Grid>
        </Border>

        <!-- 3. Presets (buttons are created from the catalog) -->
        <Border Grid.Row="3" Background="#EFF6FF" CornerRadius="8" Padding="12,7" BorderBrush="#BFDBFE" BorderThickness="1" Margin="0,0,0,10">
            <Grid>
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>
                <TextBlock Grid.Column="0" Text="Presets" FontSize="12" FontWeight="Bold" Foreground="#1E40AF" VerticalAlignment="Center" Margin="0,0,12,0"
                           ToolTip="A preset replaces the current ticks with its own list of apps"/>
                <WrapPanel x:Name="PresetPanel" Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center"/>
                <CheckBox x:Name="ChkSkipInstalledPreset" Grid.Column="2" Content="Skip apps already installed" IsChecked="True"
                          VerticalAlignment="Center" FontSize="12" Foreground="#1E3A8A" FontWeight="SemiBold"/>
            </Grid>
        </Border>

        <!-- 4. App list -->
        <Border Grid.Row="4" Background="White" CornerRadius="8" BorderBrush="#E5E7EB" BorderThickness="1" ClipToBounds="True">
            <Grid>
                <DataGrid x:Name="GridApps" AutoGenerateColumns="False" CanUserAddRows="False" CanUserDeleteRows="False"
                          CanUserResizeRows="False" HeadersVisibility="Column" GridLinesVisibility="Horizontal" HorizontalGridLinesBrush="#F3F4F6"
                          RowHeight="46" Background="White" BorderThickness="0" SelectionMode="Single" SelectionUnit="FullRow"
                          EnableRowVirtualization="True" VirtualizingPanel.VirtualizationMode="Recycling" IsReadOnly="False">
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
                        <DataGridTemplateColumn Header="App" Width="*" MinWidth="260" SortMemberPath="Name" IsReadOnly="True">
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
                        <DataGridTemplateColumn Header="Status" Width="130" SortMemberPath="InstallStatus" IsReadOnly="True">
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
                        <DataGridTextColumn Header="Installed version" Binding="{Binding InstalledVersion}" Width="125" IsReadOnly="True" Foreground="#4B5563"/>
                        <DataGridTextColumn Header="Group" Binding="{Binding Group}" Width="185" IsReadOnly="True" Foreground="#374151"/>
                        <DataGridTextColumn Header="Tags" Binding="{Binding TagsDisplay}" Width="180" IsReadOnly="True" Foreground="#6B7280"/>
                        <DataGridTextColumn Header="Source" Binding="{Binding ManagerLabel}" Width="115" IsReadOnly="True" Foreground="#374151"/>
                    </DataGrid.Columns>
                </DataGrid>
                <StackPanel x:Name="PanelEmpty" HorizontalAlignment="Center" VerticalAlignment="Center" Visibility="Collapsed" IsHitTestVisible="False">
                    <TextBlock Text="No apps match your search and filters." FontSize="14" FontWeight="SemiBold" Foreground="#374151" HorizontalAlignment="Center"/>
                    <TextBlock Text="Press Clear filters to see every app again." FontSize="12.5" Foreground="#6B7280" HorizontalAlignment="Center" Margin="0,4,0,0"/>
                </StackPanel>
            </Grid>
        </Border>

        <!-- 5. Footer -->
        <Grid Grid.Row="5" Margin="0,12,0,0">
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
</Window>
"@

$Reader = (New-Object System.Xml.XmlNodeReader $XAML)
$Window = [Windows.Markup.XamlReader]::Load($Reader)

$TxtSearch              = $Window.FindName("TxtSearch")
$TxtSearchHint          = $Window.FindName("TxtSearchHint")
$CmbGroup               = $Window.FindName("CmbGroup")
$CmbTag                 = $Window.FindName("CmbTag")
$CmbStatus              = $Window.FindName("CmbStatus")
$CmbSource              = $Window.FindName("CmbSource")
$ChkSelectedOnly        = $Window.FindName("ChkSelectedOnly")
$BtnReset               = $Window.FindName("BtnReset")
$GridApps               = $Window.FindName("GridApps")
$PanelEmpty             = $Window.FindName("PanelEmpty")
$ChkHeaderSelect        = $Window.FindName("ChkHeaderSelect")
$BtnSelectVisible       = $Window.FindName("BtnSelectVisible")
$BtnDeselectAll         = $Window.FindName("BtnDeselectAll")
$TxtStatus              = $Window.FindName("TxtStatus")
$TxtSelectionHint       = $Window.FindName("TxtSelectionHint")
$BtnRefreshInstalled    = $Window.FindName("BtnRefreshInstalled")
$BtnImport              = $Window.FindName("BtnImport")
$BtnAbout               = $Window.FindName("BtnAbout")
$BtnExport              = $Window.FindName("BtnExport")
$BtnInstall             = $Window.FindName("BtnInstall")
$PresetPanel            = $Window.FindName("PresetPanel")
$ChkSkipInstalledPreset = $Window.FindName("ChkSkipInstalledPreset")
$ChkRunAsAdmin          = $Window.FindName("ChkRunAsAdmin")
$DotWinget              = $Window.FindName("DotWinget")
$DotChoco               = $Window.FindName("DotChoco")
$DotScoop               = $Window.FindName("DotScoop")
$TxtWingetState         = $Window.FindName("TxtWingetState")
$TxtChocoState          = $Window.FindName("TxtChocoState")
$TxtScoopState          = $Window.FindName("TxtScoopState")
$BtnSetupWinget         = $Window.FindName("BtnSetupWinget")
$BtnSetupChoco          = $Window.FindName("BtnSetupChoco")
$BtnSetupScoop          = $Window.FindName("BtnSetupScoop")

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

$CollectionView = [System.Windows.Data.CollectionViewSource]::GetDefaultView($Apps)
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
            $question = "Install winget (App Installer) for $env:USERNAME?`n`nA PowerShell window downloads it from Microsoft and installs it."
            $code = "$BootstrapWingetCode`r`n`$ok = Ensure-WingetInstalled"
            $elevate = $false
        }
        'choco' {
            $question = "Install Chocolatey on this PC?`n`nA new administrator PowerShell window runs Chocolatey's official installer from community.chocolatey.org. Windows asks for admin rights first."
            $code = "$BootstrapChocoCode`r`n`$ok = Ensure-ChocoInstalled"
            $elevate = -not $IsElevated
        }
        'scoop' {
            $question = "Install Scoop for $env:USERNAME?`n`nA PowerShell window runs Scoop's official installer from get.scoop.sh. If this user's PowerShell execution policy blocks scripts, it is set to RemoteSigned for this user only, as Scoop requires."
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
    if ($e.Key -eq [System.Windows.Input.Key]::Space) { Switch-CurrentRow; $e.Handled = $true }
})

# Ctrl+F jumps to the search box
$Window.Add_PreviewKeyDown({
    param($sender, $e)
    $ctrl = ([System.Windows.Input.Keyboard]::Modifiers -band [System.Windows.Input.ModifierKeys]::Control) -ne 0
    if ($ctrl -and $e.Key -eq [System.Windows.Input.Key]::F) {
        $TxtSearch.Focus() | Out-Null
        $TxtSearch.SelectAll()
        $e.Handled = $true
    }
})

$BtnAbout.Add_Click({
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
    $tickedCount    = @($Apps | Where-Object { $_.IsSelected }).Count
    $elevation      = if ($IsElevated) { "Administrator" } else { "Standard user" }

    $aboutText = @"
$ScriptName
Version: $ScriptVersion ($ScriptReleaseDate)
Runtime: PowerShell $($PSVersionTable.PSVersion.ToString()) (WPF), $elevation

Package managers:
- winget: $wingetStatus
- Chocolatey: $chocoStatus
- Scoop: $scoopStatus

Catalog:
- Source: $CatalogLabel
- $($Apps.Count) apps across $groupCount groups
- $installedCount installed on this PC, $tickedCount ticked

What it does:
- Shows which apps are installed, with versions (winget, pip, Chocolatey, Scoop)
- Installs winget, Chocolatey and Scoop when you press their Install button,
  or by itself when a ticked app needs them
- Presets and the app list come from catalog.json
- Imports UniGetUI lists and exports .json lists or standalone .ps1 install scripts

Keyboard: Ctrl+F search, Esc clear search, Space or double-click to tick a row.
"@
    Show-Message -Text $aboutText -Title "About $ScriptName" | Out-Null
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

    $confirmText = "Install $($selectedApps.Count) app(s) in a new PowerShell window, $mode?"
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
