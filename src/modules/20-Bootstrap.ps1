# ==============================================================================
# Bootstrap.ps1 - find or install winget, Chocolatey and Scoop
# Ensure-WingetInstalled is also copied, as text, into every generated install
# script, so it must not call any other function from this project except T, which is copied with it.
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

    Write-Host (T '[!] winget was not found on this system. Starting automatic installation...') -ForegroundColor Yellow

    # 2. Fast path: register an already staged AppInstaller package
    try {
        Add-AppxPackage -RegisterByFamilyName -MainPackage Microsoft.DesktopAppInstaller_8wekyb3d8bbwe -ErrorAction Stop
        Start-Sleep -Seconds 2
        if (($env:PATH -split ';') -notcontains $appsDir) { $env:PATH += ";$appsDir" }
        if (Get-Command winget.exe -ErrorAction SilentlyContinue) {
            Write-Host (T '[+] winget registered successfully!') -ForegroundColor Green
            return $true
        }
    } catch {
        Write-Host (T '[*] AppInstaller not pre-staged. Downloading official dependencies and MSIX bundle...') -ForegroundColor Cyan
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
        Write-Host ("    " + (T '-> Architecture: {0}' $arch)) -ForegroundColor Gray

        # Latest release from GitHub. The API allows 60 unauthenticated calls per hour per
        # public IP, so a busy office can hit the limit; everything below has a fallback.
        $release = $null
        try {
            Write-Host ("    " + (T '-> Fetching latest winget release from GitHub...')) -ForegroundColor Gray
            $release = Invoke-RestMethod -Uri "https://api.github.com/repos/microsoft/winget-cli/releases/latest" -UseBasicParsing -ErrorAction Stop
        } catch {
            Write-Host ("    " + (T '-> GitHub API not available ({0}). Using fallbacks.' $($_.Exception.Message))) -ForegroundColor Gray
        }

        # 3a. Dependencies: prefer the dependency zip that ships with the same release, so the
        #     VCLibs / UI.Xaml versions always match that winget build.
        $depFiles = @()
        $depAsset = if ($release) { $release.assets | Where-Object { $_.name -like "*Dependencies*.zip" } | Select-Object -First 1 } else { $null }
        if ($depAsset) {
            try {
                $depZip = Join-Path $tempDir "Dependencies.zip"
                $depDir = Join-Path $tempDir "Dependencies"
                Write-Host ("    " + (T '-> Downloading release dependencies ({0})...' $($depAsset.name))) -ForegroundColor Gray
                Invoke-WebRequest -Uri $depAsset.browser_download_url -OutFile $depZip -UseBasicParsing -ErrorAction Stop
                Expand-Archive -Path $depZip -DestinationPath $depDir -Force
                $depFiles = @(Get-ChildItem -Path $depDir -Recurse -Include *.appx, *.msix |
                    Where-Object { $_.FullName -match "(?i)[\\/_.]$arch[\\/_.]" })
            } catch {
                Write-Host ("    " + (T '-> Dependency zip failed ({0}). Using fallback sources.' $($_.Exception.Message))) -ForegroundColor Gray
                $depFiles = @()
            }
        }
        if ($depFiles.Count -eq 0) {
            # Fallback: VCLibs from Microsoft, UI.Xaml 2.8 from NuGet
            $vcLibsPath = Join-Path $tempDir "Microsoft.VCLibs.Desktop.appx"
            Write-Host ("    " + (T '-> Downloading VCLibs Desktop Runtime ({0})...' $arch)) -ForegroundColor Gray
            Invoke-WebRequest -Uri "https://aka.ms/Microsoft.VCLibs.$arch.14.00.Desktop.appx" -OutFile $vcLibsPath -UseBasicParsing -ErrorAction Stop
            $depFiles += Get-Item -LiteralPath $vcLibsPath

            $uiXamlZip     = Join-Path $tempDir "Microsoft.UI.Xaml.zip"
            $uiXamlExtract = Join-Path $tempDir "UIXaml"
            Write-Host ("    " + (T '-> Downloading Microsoft.UI.Xaml 2.8...')) -ForegroundColor Gray
            Invoke-WebRequest -Uri "https://www.nuget.org/api/v2/package/Microsoft.UI.Xaml/2.8.6" -OutFile $uiXamlZip -UseBasicParsing -ErrorAction Stop
            Expand-Archive -Path $uiXamlZip -DestinationPath $uiXamlExtract -Force
            $uiXamlAppx = Get-ChildItem -Path (Join-Path $uiXamlExtract "tools\AppX\$arch\Release") -Filter "*.appx" -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($uiXamlAppx) { $depFiles += $uiXamlAppx }
        }

        # 3b. The App Installer bundle itself: GitHub asset, else Microsoft's short link
        $bundleUrl = if ($release) { ($release.assets | Where-Object { $_.name -like "*.msixbundle" } | Select-Object -First 1).browser_download_url } else { $null }
        if ([string]::IsNullOrWhiteSpace($bundleUrl)) { $bundleUrl = "https://aka.ms/getwinget" }
        $bundlePath = Join-Path $tempDir "Microsoft.DesktopAppInstaller.msixbundle"
        Write-Host ("    " + (T '-> Downloading App Installer bundle...')) -ForegroundColor Gray
        Invoke-WebRequest -Uri $bundleUrl -OutFile $bundlePath -UseBasicParsing -ErrorAction Stop

        # Add-AppxPackage refuses packages that are not validly signed, so a tampered download
        # fails here instead of being installed.
        Write-Host ("    " + (T '-> Installing dependencies and App Installer...')) -ForegroundColor Cyan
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
            Write-Host (T '[+] winget installed successfully!') -ForegroundColor Green
            return $true
        }
        Write-Host (T '[X] App Installer was installed but winget.exe is still not found. Sign out and back in, then retry.') -ForegroundColor Red
        return $false
    } catch {
        Write-Host (T '[X] Failed to install winget automatically: {0}' $($_.Exception.Message)) -ForegroundColor Red
        Write-Host ("    " + (T 'Please install ''App Installer'' from the Microsoft Store manually.')) -ForegroundColor Yellow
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
            Write-Host (T 'Chocolatey can only be installed from an administrator PowerShell.') -ForegroundColor Red
            return $false
        }
        Write-Host (T 'Chocolatey is not installed. Installing it from community.chocolatey.org ...') -ForegroundColor Yellow
        # Chocolatey's documented install command, run in a child process so the installer can never close this window
        $installCmd = "Set-ExecutionPolicy Bypass -Scope Process -Force; [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor 3072; iex ((New-Object System.Net.WebClient).DownloadString('https://community.chocolatey.org/install.ps1'))"
        $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($installCmd))
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded

        $root = [Environment]::GetEnvironmentVariable('ChocolateyInstall', 'Machine')
        if ([string]::IsNullOrWhiteSpace($root)) { $root = Join-Path $env:ProgramData 'chocolatey' }
        $chocoExe = Join-Path $root 'bin\choco.exe'
        if (-not (Test-Path -LiteralPath $chocoExe)) {
            Write-Host (T 'Chocolatey did not install. See the messages above.') -ForegroundColor Red
            return $false
        }
        Write-Host (T 'Chocolatey installed.') -ForegroundColor Green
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
        Write-Host (T 'Scoop is not installed. Installing it for this user from get.scoop.sh ...') -ForegroundColor Yellow

        # Scoop's commands are PowerShell scripts, so later windows need local scripts allowed.
        # Scoop documents RemoteSigned for the current user. A company Group Policy can still override it.
        $cu = [string](Get-ExecutionPolicy -Scope CurrentUser)
        $lm = [string](Get-ExecutionPolicy -Scope LocalMachine)
        if (@('Restricted', 'AllSigned') -contains $cu -or ($cu -eq 'Undefined' -and @('Restricted', 'AllSigned', 'Undefined') -contains $lm)) {
            try { Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope CurrentUser -Force -ErrorAction Stop } catch {}
            if ([string](Get-ExecutionPolicy -Scope CurrentUser) -eq 'RemoteSigned') {
                Write-Host (T 'Set the PowerShell execution policy to RemoteSigned for this user, as Scoop needs.') -ForegroundColor Gray
            }
            else {
                Write-Host (T 'Could not set the execution policy to RemoteSigned; scoop may not run in new windows.') -ForegroundColor Yellow
            }
        }

        $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        $tls = '[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 3072; '
        $installCmd = if ($isAdmin) {
            Write-Host (T 'This window runs as administrator, so Scoop is installed with -RunAsAdmin.') -ForegroundColor Yellow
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
            Write-Host (T 'Scoop did not install. See the messages above.') -ForegroundColor Red
            return $false
        }
        Write-Host (T 'Scoop installed.') -ForegroundColor Green
    }

    if (Test-Path -LiteralPath $shims) {
        if (($env:Path -split ';') -notcontains $shims) { $env:Path += ";$shims" }
    }
    return $true
}

$BootstrapChocoCode = "function Ensure-ChocoInstalled {`r`n$(${function:Ensure-ChocoInstalled})`r`n}"
$BootstrapScoopCode = "function Ensure-ScoopInstalled {`r`n$(${function:Ensure-ScoopInstalled})`r`n}"

