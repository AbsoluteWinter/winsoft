#Requires -Version 5.1
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase

# ==============================================================================
# SCRIPT METADATA & VERSIONING
# ==============================================================================
$ScriptName        = "Windows Software Batch Installer"
$ScriptVersion     = "1.6.0"
$ScriptReleaseDate = "2026-12-11"
$ScriptAuthor      = "Nam Hoang"

# ==============================================================================
# WINGET DETECTION & AUTO-INSTALLER BOOTSTRAP
# ==============================================================================
# Defined as a normal function (no Invoke-Expression). Its source text is
# re-emitted into generated install scripts through ${function:Ensure-WingetInstalled}.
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

    # 3. Full download and install (VCLibs + UI.Xaml + DesktopAppInstaller)
    $tempDir = Join-Path $env:TEMP ("WingetBootstrap_" + [guid]::NewGuid().ToString('N'))
    try {
        # Add TLS 1.2 without removing protocols that are already enabled
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        New-Item -ItemType Directory -Path $tempDir -Force | Out-Null

        # Native OS architecture, also correct for 32-bit PowerShell on 64-bit Windows and for ARM64
        $nativeArch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
        $arch = switch ($nativeArch) {
            'ARM64' { 'arm64' }
            'AMD64' { 'x64' }
            default { 'x86' }
        }

        $vcLibsUrl  = "https://aka.ms/Microsoft.VCLibs.$arch.14.00.Desktop.appx"
        $vcLibsPath = Join-Path $tempDir "Microsoft.VCLibs.Desktop.appx"
        Write-Host "    -> Downloading VCLibs Desktop Runtime ($arch)..." -ForegroundColor Gray
        Invoke-WebRequest -Uri $vcLibsUrl -OutFile $vcLibsPath -UseBasicParsing -ErrorAction Stop

        # Microsoft.UI.Xaml 2.8 from NuGet
        $uiXamlZip     = Join-Path $tempDir "Microsoft.UI.Xaml.zip"
        $uiXamlExtract = Join-Path $tempDir "UIXaml"
        Write-Host "    -> Downloading Microsoft.UI.Xaml 2.8..." -ForegroundColor Gray
        Invoke-WebRequest -Uri "https://www.nuget.org/api/v2/package/Microsoft.UI.Xaml/2.8.6" -OutFile $uiXamlZip -UseBasicParsing -ErrorAction Stop
        Expand-Archive -Path $uiXamlZip -DestinationPath $uiXamlExtract -Force
        $uiXamlAppx = Get-ChildItem -Path (Join-Path $uiXamlExtract "tools\AppX\$arch\Release") -Filter "*.appx" -ErrorAction SilentlyContinue | Select-Object -First 1

        # Latest winget bundle: GitHub API first (60 unauthenticated calls per hour per IP),
        # then Microsoft's own short link as a fallback
        $bundleUrl = $null
        try {
            Write-Host "    -> Fetching latest winget release from GitHub..." -ForegroundColor Gray
            $release   = Invoke-RestMethod -Uri "https://api.github.com/repos/microsoft/winget-cli/releases/latest" -UseBasicParsing -ErrorAction Stop
            $bundleUrl = ($release.assets | Where-Object { $_.name -like "*.msixbundle" } | Select-Object -First 1).browser_download_url
        } catch {
            Write-Host "    -> GitHub API not available ($($_.Exception.Message)). Using https://aka.ms/getwinget" -ForegroundColor Gray
        }
        if ([string]::IsNullOrWhiteSpace($bundleUrl)) { $bundleUrl = "https://aka.ms/getwinget" }

        $bundlePath = Join-Path $tempDir "Microsoft.DesktopAppInstaller.msixbundle"
        Write-Host "    -> Downloading App Installer bundle..." -ForegroundColor Gray
        Invoke-WebRequest -Uri $bundleUrl -OutFile $bundlePath -UseBasicParsing -ErrorAction Stop

        # Add-AppxPackage itself refuses packages that are not validly signed, so a tampered
        # download fails here instead of being installed.
        Write-Host "    -> Installing dependencies and App Installer..." -ForegroundColor Cyan
        $depErrors = @()
        Add-AppxPackage -Path $vcLibsPath -ErrorAction SilentlyContinue -ErrorVariable +depErrors
        if ($uiXamlAppx) {
            Add-AppxPackage -Path $uiXamlAppx.FullName -ErrorAction SilentlyContinue -ErrorVariable +depErrors
        }
        foreach ($e in $depErrors) {
            # Usually harmless ("a higher version is already installed"), but shown so a real failure is visible
            Write-Host "    [~] Dependency note: $($e.Exception.Message)" -ForegroundColor DarkYellow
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

# Source text of the function, used when writing standalone install scripts
$BootstrapWingetCode = "function Ensure-WingetInstalled {`r`n$(${function:Ensure-WingetInstalled})`r`n}"

# Check winget on GUI startup
function Test-WingetAvailable {
    return [bool]((Get-Command winget.exe -ErrorAction SilentlyContinue) -or (Test-Path (Join-Path $env:LOCALAPPDATA "Microsoft\WindowsApps\winget.exe")))
}

if (-not (Test-WingetAvailable)) {
    $promptInstall = [System.Windows.MessageBox]::Show(
        "winget (Windows Package Manager) is not detected on this PC.`n`nWould you like to automatically download and install winget now?",
        "winget Not Detected",
        [System.Windows.MessageBoxButton]::YesNo,
        [System.Windows.MessageBoxImage]::Warning
    )
    if ($promptInstall -eq [System.Windows.MessageBoxResult]::Yes) {
        $installWingetScript = "$BootstrapWingetCode`r`n`$null = Ensure-WingetInstalled`r`nWrite-Host 'You may now close this window.' -ForegroundColor Green"
        $tempWingetPs1 = Join-Path $env:TEMP ("Install-WingetBootstrap_{0}.ps1" -f [guid]::NewGuid().ToString('N'))
        Set-Content -Path $tempWingetPs1 -Value $installWingetScript -Encoding UTF8
        Start-Process powershell.exe -ArgumentList @('-NoProfile', '-NoExit', '-ExecutionPolicy', 'Bypass', '-File', "`"$tempWingetPs1`"") -Wait
        Remove-Item -Path $tempWingetPs1 -Force -ErrorAction SilentlyContinue

        # Let this GUI process (and its background scan) find the newly installed winget
        $wingetAppsDir = Join-Path $env:LOCALAPPDATA "Microsoft\WindowsApps"
        if (($env:PATH -split ';') -notcontains $wingetAppsDir) { $env:PATH += ";$wingetAppsDir" }
    }
}

# ==============================================================================
# DEFAULT CURATED APP CATALOG
# ==============================================================================
$DefaultCatalog = @(
    # --- AI & Assistants ---
    [PSCustomObject]@{ Id="Anthropic.Claude"; Name="Claude"; Version="18.35363.2"; Manager="winget"; Source="winget"; Group="AI & Assistants"; Tags=@("ai", "assistant", "anthropic") }
    [PSCustomObject]@{ Id="Anthropic.ClaudeCode"; Name="Claude Code"; Version="2.1.332"; Manager="winget"; Source="winget"; Group="AI & Assistants"; Tags=@("ai", "cli", "coding", "anthropic") }
    [PSCustomObject]@{ Id="XP8JNQFBQH6PVF"; Name="Perplexity"; Version="1.1.3"; Manager="winget"; Source="msstore"; Group="AI & Assistants"; Tags=@("ai", "search", "assistant") }

    # --- Browsers & Web ---
    [PSCustomObject]@{ Id="Brave.Brave"; Name="Brave"; Version="138.1.80.122"; Manager="winget"; Source="winget"; Group="Browsers & Web"; Tags=@("browser", "privacy", "chromium") }
    [PSCustomObject]@{ Id="Google.Chrome"; Name="Google Chrome"; Version="144.0.7559.97"; Manager="winget"; Source="winget"; Group="Browsers & Web"; Tags=@("browser", "google", "chromium") }
    [PSCustomObject]@{ Id="Google.Chrome.EXE"; Name="Google Chrome (EXE)"; Version="138.0.7204.158"; Manager="winget"; Source="winget"; Group="Browsers & Web"; Tags=@("browser", "google", "standalone") }
    [PSCustomObject]@{ Id="Mozilla.Firefox"; Name="Mozilla Firefox (en-US)"; Version="140.0.4"; Manager="winget"; Source="winget"; Group="Browsers & Web"; Tags=@("browser", "mozilla", "open-source") }
    [PSCustomObject]@{ Id="Mozilla.Firefox.ESR"; Name="Mozilla Firefox ESR (en-US)"; Version="128.12.0"; Manager="winget"; Source="winget"; Group="Browsers & Web"; Tags=@("browser", "mozilla", "enterprise") }
    [PSCustomObject]@{ Id="MullvadVPN.MullvadBrowser"; Name="Mullvad Browser"; Version="14.5.4"; Manager="winget"; Source="winget"; Group="Browsers & Web"; Tags=@("browser", "privacy", "tor-like") }
    [PSCustomObject]@{ Id="AdGuard.AdGuard"; Name="AdGuard"; Version="7.22.5271.0"; Manager="winget"; Source="winget"; Group="Browsers & Web"; Tags=@("adblock", "privacy", "dns") }

    # --- Communication & Social ---
    [PSCustomObject]@{ Id="Discord.Discord"; Name="Discord"; Version="1.0.9200"; Manager="winget"; Source="winget"; Group="Communication & Social"; Tags=@("chat", "voice", "gaming") }
    [PSCustomObject]@{ Id="Telegram.TelegramDesktop"; Name="Telegram Desktop"; Version="5.16.4"; Manager="winget"; Source="winget"; Group="Communication & Social"; Tags=@("chat", "messaging", "cloud") }
    [PSCustomObject]@{ Id="VNGCorp.Zalo"; Name="Zalo"; Version="24.12.1"; Manager="winget"; Source="winget"; Group="Communication & Social"; Tags=@("chat", "messaging", "vietnam") }
    [PSCustomObject]@{ Id="Microsoft.Teams.Classic"; Name="Microsoft Teams classic"; Version="1.4.0.22976"; Manager="winget"; Source="winget"; Group="Communication & Social"; Tags=@("work", "meeting", "microsoft") }
    [PSCustomObject]@{ Id="Mozilla.Thunderbird"; Name="Mozilla Thunderbird (en-US)"; Version="141.0"; Manager="winget"; Source="winget"; Group="Communication & Social"; Tags=@("email", "client", "open-source") }
    [PSCustomObject]@{ Id="Mozilla.Thunderbird.ESR"; Name="Mozilla Thunderbird ESR (en-US)"; Version="128.13.0"; Manager="winget"; Source="winget"; Group="Communication & Social"; Tags=@("email", "client", "enterprise") }
    [PSCustomObject]@{ Id="Proton.ProtonMail"; Name="Proton Mail"; Version="1.8.1"; Manager="winget"; Source="winget"; Group="Communication & Social"; Tags=@("email", "privacy", "encrypted") }
    [PSCustomObject]@{ Id="Proton.ProtonMailBridge"; Name="Proton Mail Bridge"; Version="3.21.2"; Manager="winget"; Source="winget"; Group="Communication & Social"; Tags=@("email", "imap", "privacy") }
    [PSCustomObject]@{ Id="Tutanota.Tutanota"; Name="Tutanota Desktop"; Version="299.250725.1"; Manager="winget"; Source="winget"; Group="Communication & Social"; Tags=@("email", "privacy", "encrypted") }

    # --- Development & IDEs ---
    [PSCustomObject]@{ Id="Microsoft.VisualStudioCode"; Name="Microsoft Visual Studio Code"; Version="1.102.1"; Manager="winget"; Source="winget"; Group="Development & IDEs"; Tags=@("editor", "ide", "microsoft") }
    [PSCustomObject]@{ Id="VSCodium.VSCodium"; Name="VSCodium"; Version="1.102.14746"; Manager="winget"; Source="winget"; Group="Development & IDEs"; Tags=@("editor", "ide", "open-source") }
    [PSCustomObject]@{ Id="Google.Antigravity"; Name="Antigravity"; Version="2.39.0"; Manager="winget"; Source="winget"; Group="Development & IDEs"; Tags=@("ide", "ai", "google") }
    [PSCustomObject]@{ Id="Microsoft.VisualStudio.Community"; Name="Visual Studio Community 2026"; Version="18.13.0"; Manager="winget"; Source="winget"; Group="Development & IDEs"; Tags=@("ide", "dotnet", "cpp") }
    [PSCustomObject]@{ Id="Microsoft.VisualStudio.Professional"; Name="Visual Studio Professional 2026"; Version="18.13.0"; Manager="winget"; Source="winget"; Group="Development & IDEs"; Tags=@("ide", "dotnet", "enterprise") }
    [PSCustomObject]@{ Id="Microsoft.VisualStudio.Enterprise"; Name="Visual Studio Enterprise 2026"; Version="18.13.0"; Manager="winget"; Source="winget"; Group="Development & IDEs"; Tags=@("ide", "dotnet", "enterprise") }
    [PSCustomObject]@{ Id="Microsoft.VisualStudio.2022.Community"; Name="Visual Studio Community 2022"; Version="17.14.9"; Manager="winget"; Source="winget"; Group="Development & IDEs"; Tags=@("ide", "dotnet", "cpp") }
    [PSCustomObject]@{ Id="Microsoft.VisualStudio.2022.Professional"; Name="Visual Studio Professional 2022"; Version="17.14.9"; Manager="winget"; Source="winget"; Group="Development & IDEs"; Tags=@("ide", "dotnet", "enterprise") }
    [PSCustomObject]@{ Id="Microsoft.VisualStudio.2022.Enterprise"; Name="Visual Studio Enterprise 2022"; Version="17.14.9"; Manager="winget"; Source="winget"; Group="Development & IDEs"; Tags=@("ide", "dotnet", "enterprise") }
    [PSCustomObject]@{ Id="Microsoft.VisualStudio.2019.Professional"; Name="Visual Studio Professional 2019"; Version="16.11.49"; Manager="winget"; Source="winget"; Group="Development & IDEs"; Tags=@("ide", "legacy", "dotnet") }
    [PSCustomObject]@{ Id="Microsoft.VisualStudio.2019.Enterprise"; Name="Visual Studio Enterprise 2019"; Version="16.11.49"; Manager="winget"; Source="winget"; Group="Development & IDEs"; Tags=@("ide", "legacy", "dotnet") }
    [PSCustomObject]@{ Id="Microsoft.VisualStudio.2017.Enterprise"; Name="Visual Studio Enterprise 2017"; Version="15.9.70"; Manager="winget"; Source="winget"; Group="Development & IDEs"; Tags=@("ide", "legacy", "dotnet") }
    [PSCustomObject]@{ Id="Git.Git"; Name="Git"; Version="2.50.1"; Manager="winget"; Source="winget"; Group="Development & IDEs"; Tags=@("vcs", "cli", "git") }
    [PSCustomObject]@{ Id="GitHub.GitHubDesktop"; Name="GitHub Desktop"; Version="3.5.1"; Manager="winget"; Source="winget"; Group="Development & IDEs"; Tags=@("vcs", "gui", "git") }
    [PSCustomObject]@{ Id="Docker.DockerDesktop"; Name="Docker Desktop"; Version="4.43.2"; Manager="winget"; Source="winget"; Group="Development & IDEs"; Tags=@("containers", "devops", "virtualization") }
    [PSCustomObject]@{ Id="Microsoft.WSL"; Name="Windows Subsystem for Linux"; Version="2.7.3.0"; Manager="winget"; Source="winget"; Group="Development & IDEs"; Tags=@("linux", "cli", "virtualization") }
    [PSCustomObject]@{ Id="Microsoft.WindowsTerminal"; Name="Windows Terminal"; Version="1.22.11751.0"; Manager="winget"; Source="winget"; Group="Development & IDEs"; Tags=@("terminal", "cli", "shell") }
    [PSCustomObject]@{ Id="OpenJS.NodeJS"; Name="Node.js"; Version="24.4.1"; Manager="winget"; Source="winget"; Group="Development & IDEs"; Tags=@("javascript", "runtime", "web") }
    [PSCustomObject]@{ Id="OpenJS.NodeJS.LTS"; Name="Node.js (LTS)"; Version="22.17.1"; Manager="winget"; Source="winget"; Group="Development & IDEs"; Tags=@("javascript", "runtime", "lts") }
    [PSCustomObject]@{ Id="9NQ7512CXL7T"; Name="Python Install Manager"; Version="Unknown"; Manager="winget"; Source="msstore"; Group="Development & IDEs"; Tags=@("python", "runtime", "manager") }
    [PSCustomObject]@{ Id="astral-sh.uv"; Name="uv"; Version="0.13.13"; Manager="winget"; Source="winget"; Group="Development & IDEs"; Tags=@("python", "package-manager", "cli") }
    [PSCustomObject]@{ Id="absfuyu"; Name="Absfuyu"; Version="6.7.0"; Manager="pip"; Source="pip"; Group="Development & IDEs"; Tags=@("python", "pip", "library") }
    [PSCustomObject]@{ Id="Postman.Postman"; Name="Postman"; Version="11.54.6"; Manager="winget"; Source="winget"; Group="Development & IDEs"; Tags=@("api", "testing", "http") }
    [PSCustomObject]@{ Id="Telerik.Fiddler.Classic"; Name="Progress Telerik Fiddler Classic"; Version="5.0.20253.3311"; Manager="winget"; Source="winget"; Group="Development & IDEs"; Tags=@("proxy", "debugging", "network") }
    [PSCustomObject]@{ Id="DevToys-app.DevToys"; Name="DevToys"; Version="2.0-preview.9"; Manager="winget"; Source="winget"; Group="Development & IDEs"; Tags=@("utilities", "encoding", "json") }
    [PSCustomObject]@{ Id="DBeaver.DBeaver.Community"; Name="DBeaver"; Version="26.3.0"; Manager="winget"; Source="winget"; Group="Development & IDEs"; Tags=@("database", "sql", "gui") }
    [PSCustomObject]@{ Id="DBBrowserForSQLite.DBBrowserForSQLite"; Name="DB Browser for SQLite"; Version="3.13.1"; Manager="winget"; Source="winget"; Group="Development & IDEs"; Tags=@("database", "sqlite", "gui") }
    [PSCustomObject]@{ Id="PostgreSQL.pgAdmin"; Name="pgAdmin 4"; Version="9.19"; Manager="winget"; Source="winget"; Group="Development & IDEs"; Tags=@("database", "postgres", "sql") }
    [PSCustomObject]@{ Id="Puppet.puppet-agent"; Name="Puppet Agent"; Version="8.10.0"; Manager="winget"; Source="winget"; Group="Development & IDEs"; Tags=@("devops", "automation", "config") }
    [PSCustomObject]@{ Id="Emurasoft.EmEditor"; Name="EmEditor"; Version="25.2.2"; Manager="winget"; Source="winget"; Group="Development & IDEs"; Tags=@("text-editor", "large-files", "csv") }
    [PSCustomObject]@{ Id="Notepad++.Notepad++"; Name="Notepad++"; Version="8.9.9.1"; Manager="winget"; Source="winget"; Group="Development & IDEs"; Tags=@("text-editor", "lightweight", "open-source") }

    # --- Security & Privacy ---
    [PSCustomObject]@{ Id="Bitwarden.Bitwarden"; Name="Bitwarden"; Version="2025.6.1"; Manager="winget"; Source="winget"; Group="Security & Privacy"; Tags=@("password-manager", "cloud", "open-source") }
    [PSCustomObject]@{ Id="KeePassXCTeam.KeePassXC"; Name="KeePassXC"; Version="2.7.10"; Manager="winget"; Source="winget"; Group="Security & Privacy"; Tags=@("password-manager", "offline", "open-source") }
    [PSCustomObject]@{ Id="Proton.ProtonPass"; Name="Proton Pass"; Version="1.32.2"; Manager="winget"; Source="winget"; Group="Security & Privacy"; Tags=@("password-manager", "privacy", "proton") }
    [PSCustomObject]@{ Id="ente-io.auth-desktop"; Name="Ente Auth"; Version="4.4.3"; Manager="winget"; Source="winget"; Group="Security & Privacy"; Tags=@("2fa", "totp", "security") }
    [PSCustomObject]@{ Id="Cryptomator.Cryptomator"; Name="Cryptomator"; Version="1.17.1"; Manager="winget"; Source="winget"; Group="Security & Privacy"; Tags=@("encryption", "cloud", "vault") }
    [PSCustomObject]@{ Id="IDRIX.VeraCrypt"; Name="VeraCrypt"; Version="1.26.24"; Manager="winget"; Source="winget"; Group="Security & Privacy"; Tags=@("encryption", "disk", "vault") }
    [PSCustomObject]@{ Id="Safing.Portmaster"; Name="Portmaster"; Version="1.6.5"; Manager="winget"; Source="winget"; Group="Security & Privacy"; Tags=@("firewall", "privacy", "dns") }

    # --- Networking & Remote Access ---
    [PSCustomObject]@{ Id="Tailscale.Tailscale"; Name="Tailscale"; Version="1.92.5"; Manager="winget"; Source="winget"; Group="Networking & Remote Access"; Tags=@("vpn", "mesh", "wireguard") }
    [PSCustomObject]@{ Id="Netbird.Netbird"; Name="Netbird"; Version="0.67.1"; Manager="winget"; Source="winget"; Group="Networking & Remote Access"; Tags=@("vpn", "mesh", "open-source") }
    [PSCustomObject]@{ Id="WireGuard.WireGuard"; Name="WireGuard"; Version="1.1.1"; Manager="winget"; Source="winget"; Group="Networking & Remote Access"; Tags=@("vpn", "tunnel", "networking") }
    [PSCustomObject]@{ Id="Proton.ProtonVPN"; Name="Proton VPN"; Version="4.2.0"; Manager="winget"; Source="winget"; Group="Networking & Remote Access"; Tags=@("vpn", "privacy", "proton") }
    [PSCustomObject]@{ Id="Initex.YogaDNS"; Name="YogaDNS"; Version="1.47"; Manager="winget"; Source="winget"; Group="Networking & Remote Access"; Tags=@("dns", "doh", "networking") }
    [PSCustomObject]@{ Id="Famatech.AdvancedIPScanner"; Name="Advanced IP Scanner"; Version="2.5.4594.1"; Manager="winget"; Source="winget"; Group="Networking & Remote Access"; Tags=@("lan", "scanner", "network") }
    [PSCustomObject]@{ Id="RustDesk.RustDesk"; Name="RustDesk"; Version="1.4.1"; Manager="winget"; Source="winget"; Group="Networking & Remote Access"; Tags=@("remote-desktop", "self-hosted", "open-source") }
    [PSCustomObject]@{ Id="Parsec.Parsec"; Name="Parsec"; Version="150.99.0.0"; Manager="winget"; Source="winget"; Group="Networking & Remote Access"; Tags=@("remote-desktop", "low-latency", "gaming") }
    [PSCustomObject]@{ Id="DucFabulous.UltraViewer"; Name="UltraViewer"; Version="6.6.124"; Manager="winget"; Source="winget"; Group="Networking & Remote Access"; Tags=@("remote-desktop", "support", "vietnam") }
    [PSCustomObject]@{ Id="LocalSend.LocalSend"; Name="LocalSend"; Version="1.17.0"; Manager="winget"; Source="winget"; Group="Networking & Remote Access"; Tags=@("file-transfer", "lan", "cross-platform") }
    [PSCustomObject]@{ Id="Tonec.InternetDownloadManager"; Name="Internet Download Manager"; Version="6.42.42"; Manager="winget"; Source="winget"; Group="Networking & Remote Access"; Tags=@("downloader", "accelerator", "http") }
    [PSCustomObject]@{ Id="AhmedNefzaoui.MisterDownloadManager"; Name="Mister Download Manager"; Version="0.5.2"; Manager="winget"; Source="winget"; Group="Networking & Remote Access"; Tags=@("downloader", "open-source", "http") }
    [PSCustomObject]@{ Id="qBittorrent.qBittorrent"; Name="qBittorrent"; Version="5.1.2"; Manager="winget"; Source="winget"; Group="Networking & Remote Access"; Tags=@("torrent", "p2p", "open-source") }

    # --- Multimedia & Graphics ---
    [PSCustomObject]@{ Id="VideoLAN.VLC"; Name="VLC media player"; Version="3.0.21"; Manager="winget"; Source="winget"; Group="Multimedia & Graphics"; Tags=@("video", "player", "codecs") }
    [PSCustomObject]@{ Id="CodecGuide.K-LiteCodecPack.Standard"; Name="K-Lite Codec Pack Standard"; Version="19.0.5"; Manager="winget"; Source="winget"; Group="Multimedia & Graphics"; Tags=@("codecs", "video", "mpc-hc") }
    [PSCustomObject]@{ Id="Apple.QuickTime"; Name="QuickTime"; Version="7.79.80.95"; Manager="winget"; Source="winget"; Group="Multimedia & Graphics"; Tags=@("video", "apple", "legacy") }
    [PSCustomObject]@{ Id="9P4CLT2RJ1RS"; Name="MusicBee"; Version="Unknown"; Manager="winget"; Source="msstore"; Group="Multimedia & Graphics"; Tags=@("audio", "music", "player") }
    [PSCustomObject]@{ Id="PeterPawlowski.foobar2000"; Name="foobar2000"; Version="2.24.6"; Manager="winget"; Source="winget"; Group="Multimedia & Graphics"; Tags=@("audio", "music", "lightweight") }
    [PSCustomObject]@{ Id="Spotify.Spotify"; Name="Spotify"; Version="1.2.68.528.g50f97d42"; Manager="winget"; Source="winget"; Group="Multimedia & Graphics"; Tags=@("music", "streaming", "audio") }
    [PSCustomObject]@{ Id="Audacity.Audacity"; Name="Audacity"; Version="3.7.4"; Manager="winget"; Source="winget"; Group="Multimedia & Graphics"; Tags=@("audio", "editor", "recording") }
    [PSCustomObject]@{ Id="VB-Audio.Voicemeeter"; Name="Voicemeeter"; Version="1.1.2.2"; Manager="winget"; Source="winget"; Group="Multimedia & Graphics"; Tags=@("audio", "mixer", "virtual-audio") }
    [PSCustomObject]@{ Id="VB-Audio.Voicemeeter.Banana"; Name="Voicemeeter Banana"; Version="2.1.2.2"; Manager="winget"; Source="winget"; Group="Multimedia & Graphics"; Tags=@("audio", "mixer", "virtual-audio") }
    [PSCustomObject]@{ Id="VB-Audio.Voicemeeter.Potato"; Name="Voicemeeter Potato"; Version="3.1.2.2"; Manager="winget"; Source="winget"; Group="Multimedia & Graphics"; Tags=@("audio", "mixer", "virtual-audio") }
    [PSCustomObject]@{ Id="File-New-Project.EarTrumpet"; Name="EarTrumpet"; Version="2.3.0.0"; Manager="winget"; Source="winget"; Group="Multimedia & Graphics"; Tags=@("audio", "volume", "tray") }
    [PSCustomObject]@{ Id="Musescore.Musescore"; Name="MuseScore"; Version="4.6.4.253351238"; Manager="winget"; Source="winget"; Group="Multimedia & Graphics"; Tags=@("music", "notation", "sheet-music") }
    [PSCustomObject]@{ Id="OBSProject.OBSStudio"; Name="OBS Studio"; Version="31.1.1"; Manager="winget"; Source="winget"; Group="Multimedia & Graphics"; Tags=@("streaming", "screen-recording", "video") }
    [PSCustomObject]@{ Id="KDE.Kdenlive"; Name="Kdenlive"; Version="25.04.3"; Manager="winget"; Source="winget"; Group="Multimedia & Graphics"; Tags=@("video-editor", "open-source", "kde") }
    [PSCustomObject]@{ Id="Natron.Natron"; Name="Natron"; Version="2.5.0"; Manager="winget"; Source="winget"; Group="Multimedia & Graphics"; Tags=@("vfx", "compositing", "video") }
    [PSCustomObject]@{ Id="Gyan.FFmpeg"; Name="FFmpeg"; Version="7.1.1"; Manager="winget"; Source="winget"; Group="Multimedia & Graphics"; Tags=@("video", "cli", "transcode") }
    [PSCustomObject]@{ Id="HandBrake.HandBrake"; Name="HandBrake"; Version="1.9.2"; Manager="winget"; Source="winget"; Group="Multimedia & Graphics"; Tags=@("video", "transcode", "encoder") }
    [PSCustomObject]@{ Id="MoritzBunkus.MKVToolNix"; Name="MKVToolNix"; Version="93.0.0"; Manager="winget"; Source="winget"; Group="Multimedia & Graphics"; Tags=@("video", "mkv", "muxing") }
    [PSCustomObject]@{ Id="Aegisub.Aegisub"; Name="Aegisub"; Version="3.4.2"; Manager="winget"; Source="winget"; Group="Multimedia & Graphics"; Tags=@("subtitles", "ass", "video") }
    [PSCustomObject]@{ Id="Nikse.SubtitleEdit"; Name="Subtitle Edit"; Version="4.0.12.0"; Manager="winget"; Source="winget"; Group="Multimedia & Graphics"; Tags=@("subtitles", "srt", "ocr") }
    [PSCustomObject]@{ Id="BlenderFoundation.Blender"; Name="blender"; Version="4.5.0"; Manager="winget"; Source="winget"; Group="Multimedia & Graphics"; Tags=@("3d", "modeling", "rendering") }
    [PSCustomObject]@{ Id="Canva.Affinity"; Name="Affinity"; Version="3.2.1.4425"; Manager="winget"; Source="winget"; Group="Multimedia & Graphics"; Tags=@("design", "photo", "vector") }
    [PSCustomObject]@{ Id="GIMP.GIMP.3"; Name="GIMP"; Version="3.0.4.0"; Manager="winget"; Source="winget"; Group="Multimedia & Graphics"; Tags=@("image-editor", "raster", "open-source") }
    [PSCustomObject]@{ Id="Inkscape.Inkscape"; Name="Inkscape"; Version="1.4.2"; Manager="winget"; Source="winget"; Group="Multimedia & Graphics"; Tags=@("vector", "svg", "design") }
    [PSCustomObject]@{ Id="RawTherapee.RawTherapee"; Name="RawTherapee"; Version="5.12"; Manager="winget"; Source="winget"; Group="Multimedia & Graphics"; Tags=@("photo", "raw", "photography") }
    [PSCustomObject]@{ Id="KDE.digiKam"; Name="digiKam"; Version="8.7.0"; Manager="winget"; Source="winget"; Group="Multimedia & Graphics"; Tags=@("photo-manager", "dam", "photography") }
    [PSCustomObject]@{ Id="ente-io.photos-desktop"; Name="ente"; Version="1.7.14"; Manager="winget"; Source="winget"; Group="Multimedia & Graphics"; Tags=@("photos", "cloud", "encrypted") }
    [PSCustomObject]@{ Id="DuongDieuPhap.ImageGlass"; Name="ImageGlass"; Version="9.3.2.520"; Manager="winget"; Source="winget"; Group="Multimedia & Graphics"; Tags=@("image-viewer", "lightweight", "open-source") }
    [PSCustomObject]@{ Id="ThioJoe.SvgThumbnailExtension"; Name="Thio's SVG Thumbnail Extension"; Version="1.8.3"; Manager="winget"; Source="winget"; Group="Multimedia & Graphics"; Tags=@("explorer", "svg", "shell-extension") }
    [PSCustomObject]@{ Id="9MVZQVXJBQ9V"; Name="AV1 Video Extension"; Version="Unknown"; Manager="winget"; Source="msstore"; Group="Multimedia & Graphics"; Tags=@("codec", "windows", "av1") }
    [PSCustomObject]@{ Id="9N4D0MSMP0PT"; Name="VP9 Video Extensions"; Version="Unknown"; Manager="winget"; Source="msstore"; Group="Multimedia & Graphics"; Tags=@("codec", "windows", "vp9") }
    [PSCustomObject]@{ Id="9N5TDP8VCMHS"; Name="Web Media Extensions"; Version="Unknown"; Manager="winget"; Source="msstore"; Group="Multimedia & Graphics"; Tags=@("codec", "windows", "ogg") }
    [PSCustomObject]@{ Id="9N95Q1ZZPMH4"; Name="MPEG-2 Video Extension"; Version="Unknown"; Manager="winget"; Source="msstore"; Group="Multimedia & Graphics"; Tags=@("codec", "windows", "mpeg2") }
    [PSCustomObject]@{ Id="9PB0TRCNRHFX"; Name="AVC Encoder Video Extension"; Version="Unknown"; Manager="winget"; Source="msstore"; Group="Multimedia & Graphics"; Tags=@("codec", "windows", "h264") }
    [PSCustomObject]@{ Id="9MZPRTH5C0TB"; Name="JPEG XL Image Extension"; Version="Unknown"; Manager="winget"; Source="msstore"; Group="Multimedia & Graphics"; Tags=@("codec", "image", "jxl") }
    [PSCustomObject]@{ Id="9PG2DK419DRG"; Name="WebP Image Extension"; Version="Unknown"; Manager="winget"; Source="msstore"; Group="Multimedia & Graphics"; Tags=@("codec", "image", "webp") }
    [PSCustomObject]@{ Id="9PMMSR1CGPWG"; Name="HEIF Image Extension"; Version="Unknown"; Manager="winget"; Source="msstore"; Group="Multimedia & Graphics"; Tags=@("codec", "image", "heif") }

    # --- Office & Documents ---
    [PSCustomObject]@{ Id="Microsoft.Office"; Name="Microsoft 365 Apps for enterprise"; Version="16.0.18925.20138"; Manager="winget"; Source="winget"; Group="Office & Documents"; Tags=@("office", "word", "excel") }
    [PSCustomObject]@{ Id="ONLYOFFICE.DesktopEditors"; Name="ONLYOFFICE Desktop Editors"; Version="10.0.0"; Manager="winget"; Source="winget"; Group="Office & Documents"; Tags=@("office", "open-source", "docx") }
    [PSCustomObject]@{ Id="TheDocumentFoundation.LibreOffice"; Name="LibreOffice"; Version="25.2.5.2"; Manager="winget"; Source="winget"; Group="Office & Documents"; Tags=@("office", "open-source", "suite") }
    [PSCustomObject]@{ Id="Microsoft.PowerBI"; Name="Microsoft PowerBI Desktop"; Version="2.145.1105.0"; Manager="winget"; Source="winget"; Group="Office & Documents"; Tags=@("bi", "analytics", "dashboard") }
    [PSCustomObject]@{ Id="Obsidian.Obsidian"; Name="Obsidian"; Version="1.8.10"; Manager="winget"; Source="winget"; Group="Office & Documents"; Tags=@("notes", "markdown", "pkm") }
    [PSCustomObject]@{ Id="JohnMacFarlane.Pandoc"; Name="Pandoc"; Version="3.8.3"; Manager="winget"; Source="winget"; Group="Office & Documents"; Tags=@("converter", "markdown", "cli") }
    [PSCustomObject]@{ Id="Typst.Typst"; Name="Typst"; Version="0.14.2"; Manager="winget"; Source="winget"; Group="Office & Documents"; Tags=@("typesetting", "latex-alt", "pdf") }
    [PSCustomObject]@{ Id="TrackerSoftware.PDF-XChangeEditor"; Name="PDF-XChange Editor"; Version="10.6.0.396"; Manager="winget"; Source="winget"; Group="Office & Documents"; Tags=@("pdf", "editor", "ocr") }
    [PSCustomObject]@{ Id="PDFArranger.PDFArranger"; Name="PDF Arranger"; Version="1.12.1"; Manager="winget"; Source="winget"; Group="Office & Documents"; Tags=@("pdf", "merge", "split") }
    [PSCustomObject]@{ Id="KDE.Okular"; Name="Okular"; Version="25.12.0"; Manager="winget"; Source="winget"; Group="Office & Documents"; Tags=@("pdf", "reader", "kde") }
    [PSCustomObject]@{ Id="SumatraPDF.SumatraPDF"; Name="SumatraPDF"; Version="3.5.2"; Manager="winget"; Source="winget"; Group="Office & Documents"; Tags=@("pdf", "reader", "lightweight") }
    [PSCustomObject]@{ Id="calibre.calibre"; Name="calibre"; Version="8.7.0"; Manager="winget"; Source="winget"; Group="Office & Documents"; Tags=@("ebook", "epub", "library") }
    [PSCustomObject]@{ Id="Amazon.Kindle"; Name="Amazon Kindle"; Version="2.7.1.70978"; Manager="winget"; Source="winget"; Group="Office & Documents"; Tags=@("ebook", "reader", "amazon") }
    [PSCustomObject]@{ Id="ciromattia.KCC"; Name="Kindle Comic Converter"; Version="8.0.4"; Manager="winget"; Source="winget"; Group="Office & Documents"; Tags=@("ebook", "manga", "comic") }
    [PSCustomObject]@{ Id="Gramps.Gramps"; Name="GrampsAIO"; Version="6.0.0"; Manager="winget"; Source="winget"; Group="Office & Documents"; Tags=@("genealogy", "family-tree", "research") }

    # --- Productivity & Desktop Utilities ---
    [PSCustomObject]@{ Id="Microsoft.PowerToys"; Name="PowerToys"; Version="0.92.1"; Manager="winget"; Source="winget"; Group="Productivity & Desktop"; Tags=@("windows", "utilities", "microsoft") }
    [PSCustomObject]@{ Id="AutoHotkey.AutoHotkey"; Name="AutoHotkey"; Version="2.0.19"; Manager="winget"; Source="winget"; Group="Productivity & Desktop"; Tags=@("automation", "scripting", "hotkeys") }
    [PSCustomObject]@{ Id="Espanso.Espanso"; Name="Espanso"; Version="2.2.3"; Manager="winget"; Source="winget"; Group="Productivity & Desktop"; Tags=@("text-expander", "typing", "automation") }
    [PSCustomObject]@{ Id="ElementLabs.Bionic"; Name="Bionic"; Version="1.2.6+2"; Manager="winget"; Source="winget"; Group="Productivity & Desktop"; Tags=@("reading", "focus", "accessibility") }
    [PSCustomObject]@{ Id="Ditto.Ditto"; Name="Ditto"; Version="3.24.246.0"; Manager="winget"; Source="winget"; Group="Productivity & Desktop"; Tags=@("clipboard", "history", "productivity") }
    [PSCustomObject]@{ Id="PasteBar.PasteBar"; Name="PasteBar"; Version="0.6.2"; Manager="winget"; Source="winget"; Group="Productivity & Desktop"; Tags=@("clipboard", "snippets", "productivity") }
    [PSCustomObject]@{ Id="voidtools.Everything"; Name="Everything"; Version="1.4.1.1026"; Manager="winget"; Source="winget"; Group="Productivity & Desktop"; Tags=@("search", "files", "instant") }
    [PSCustomObject]@{ Id="stnkl.EverythingToolbar"; Name="EverythingToolbar"; Version="1.5.5"; Manager="winget"; Source="winget"; Group="Productivity & Desktop"; Tags=@("search", "taskbar", "everything") }
    [PSCustomObject]@{ Id="Bopsoft.Listary"; Name="Listary"; Version="6.3"; Manager="winget"; Source="winget"; Group="Productivity & Desktop"; Tags=@("launcher", "search", "files") }
    [PSCustomObject]@{ Id="FilesCommunity.Files"; Name="Files - Stable"; Version="4.4.0"; Manager="winget"; Source="winget"; Group="Productivity & Desktop"; Tags=@("file-manager", "explorer", "tabs") }
    [PSCustomObject]@{ Id="yorukot.superfile"; Name="superfile"; Version="v1.6.1"; Manager="winget"; Source="winget"; Group="Productivity & Desktop"; Tags=@("file-manager", "tui", "terminal") }
    [PSCustomObject]@{ Id="UniKey.UniKey"; Name="UniKey"; Version="4.5.230808"; Manager="winget"; Source="winget"; Group="Productivity & Desktop"; Tags=@("ime", "vietnamese", "keyboard") }

    # --- Storage, Backup & Cloud ---
    [PSCustomObject]@{ Id="7zip.7zip"; Name="7-Zip"; Version="26.01"; Manager="winget"; Source="winget"; Group="Storage & Backup"; Tags=@("archive", "zip", "compression") }
    [PSCustomObject]@{ Id="RARLab.WinRAR"; Name="WinRAR"; Version="7.01.0"; Manager="winget"; Source="winget"; Group="Storage & Backup"; Tags=@("archive", "rar", "compression") }
    [PSCustomObject]@{ Id="AOMEI.Backupper.Standard"; Name="AOMEI Backupper"; Version="8.5.1"; Manager="winget"; Source="winget"; Group="Storage & Backup"; Tags=@("backup", "cloning", "recovery") }
    [PSCustomObject]@{ Id="Rclone.Rclone"; Name="Rclone"; Version="1.70.3"; Manager="winget"; Source="winget"; Group="Storage & Backup"; Tags=@("cloud", "sync", "cli") }
    [PSCustomObject]@{ Id="WinFsp.WinFsp"; Name="WinFsp 2025"; Version="1.12.22301"; Manager="winget"; Source="winget"; Group="Storage & Backup"; Tags=@("filesystem", "mount", "driver") }
    [PSCustomObject]@{ Id="Microsoft.OneDrive"; Name="Microsoft OneDrive"; Version="25.122.0624.0004"; Manager="winget"; Source="winget"; Group="Storage & Backup"; Tags=@("cloud", "sync", "microsoft") }
    [PSCustomObject]@{ Id="Proton.ProtonDrive"; Name="Proton Drive"; Version="1.11.1"; Manager="winget"; Source="winget"; Group="Storage & Backup"; Tags=@("cloud", "sync", "encrypted") }
    [PSCustomObject]@{ Id="JAMSoftware.TreeSize.Free"; Name="TreeSize Free"; Version="4.7.3"; Manager="winget"; Source="winget"; Group="Storage & Backup"; Tags=@("disk-space", "analyzer", "storage") }
    [PSCustomObject]@{ Id="qarmin.krokiet.vulkan"; Name="Krokiet"; Version="12.0.2"; Manager="winget"; Source="winget"; Group="Storage & Backup"; Tags=@("duplicates", "cleaner", "rust") }
    [PSCustomObject]@{ Id="MiniTool.PartitionWizard.Free"; Name="MiniTool Partition Wizard Free"; Version="12.8"; Manager="winget"; Source="winget"; Group="Storage & Backup"; Tags=@("partition", "disk", "formatting") }
    [PSCustomObject]@{ Id="Ventoy.Ventoy"; Name="Ventoy"; Version="1.1.05"; Manager="winget"; Source="winget"; Group="Storage & Backup"; Tags=@("usb", "bootable", "iso") }
    [PSCustomObject]@{ Id="PowerSoftware.AnyBurn"; Name="AnyBurn"; Version="6.8"; Manager="winget"; Source="winget"; Group="Storage & Backup"; Tags=@("iso", "disc", "burner") }

    # --- System & Hardware Monitoring ---
    [PSCustomObject]@{ Id="Microsoft.Sysinternals.ProcessExplorer"; Name="Process Explorer"; Version="17.06"; Manager="winget"; Source="winget"; Group="System & Hardware"; Tags=@("task-manager", "sysinternals", "debugging") }
    [PSCustomObject]@{ Id="HiBitSoftware.HiBitUninstaller"; Name="HiBit Uninstaller"; Version="3.2.55.100"; Manager="winget"; Source="winget"; Group="System & Hardware"; Tags=@("uninstaller", "cleaner", "registry") }
    [PSCustomObject]@{ Id="GeekUninstaller.GeekUninstaller"; Name="Geek Uninstaller"; Version="1.5.2.165"; Manager="winget"; Source="winget"; Group="System & Hardware"; Tags=@("uninstaller", "lightweight", "cleaner") }
    [PSCustomObject]@{ Id="HiBitSoftware.StartUpManager"; Name="HiBit Startup Manager"; Version="2.6.60.100"; Manager="winget"; Source="winget"; Group="System & Hardware"; Tags=@("startup", "boot", "optimization") }
    [PSCustomObject]@{ Id="Henry++.MemReduct"; Name="Mem Reduct"; Version="3.5.2"; Manager="winget"; Source="winget"; Group="System & Hardware"; Tags=@("ram", "memory", "cleaner") }
    [PSCustomObject]@{ Id="zhongyang219.TrafficMonitor.Lite"; Name="TrafficMonitor (Lite)"; Version="1.85.1"; Manager="winget"; Source="winget"; Group="System & Hardware"; Tags=@("monitor", "network", "taskbar") }
    [PSCustomObject]@{ Id="REALiX.HWiNFO"; Name="HWiNFO"; Version="8.60"; Manager="winget"; Source="winget"; Group="System & Hardware"; Tags=@("sensors", "hardware", "diagnostics") }
    [PSCustomObject]@{ Id="FinalWire.AIDA64.Extreme"; Name="AIDA64 Extreme"; Version="7.7"; Manager="winget"; Source="winget"; Group="System & Hardware"; Tags=@("benchmark", "hardware", "diagnostics") }
    [PSCustomObject]@{ Id="CPUID.CPU-Z"; Name="CPUID CPU-Z"; Version="3.02"; Manager="winget"; Source="winget"; Group="System & Hardware"; Tags=@("cpu", "specs", "hardware") }
    [PSCustomObject]@{ Id="TechPowerUp.GPU-Z"; Name="TechPowerUp GPU-Z"; Version="2.72.0"; Manager="winget"; Source="winget"; Group="System & Hardware"; Tags=@("gpu", "specs", "hardware") }
    [PSCustomObject]@{ Id="CrystalDewWorld.CrystalDiskInfo"; Name="CrystalDiskInfo"; Version="9.7.0"; Manager="winget"; Source="winget"; Group="System & Hardware"; Tags=@("ssd", "smart", "health") }
    [PSCustomObject]@{ Id="CrystalDewWorld.CrystalDiskMark"; Name="CrystalDiskMark"; Version="9.0.3"; Manager="winget"; Source="winget"; Group="System & Hardware"; Tags=@("ssd", "benchmark", "speed") }
    [PSCustomObject]@{ Id="OCBase.OCCT.Personal"; Name="OCCT"; Version="17.2.7.0"; Manager="winget"; Source="winget"; Group="System & Hardware"; Tags=@("stress-test", "stability", "hardware") }
    [PSCustomObject]@{ Id="Rem0o.FanControl"; Name="FanControl"; Version="288"; Manager="winget"; Source="winget"; Group="System & Hardware"; Tags=@("cooling", "fans", "temperature") }
    [PSCustomObject]@{ Id="Oracle.VirtualBox"; Name="Oracle VM VirtualBox"; Version="7.1.12"; Manager="winget"; Source="winget"; Group="System & Hardware"; Tags=@("vm", "virtualization", "hypervisor") }
    [PSCustomObject]@{ Id="Microsoft.AppInstaller"; Name="App Installer"; Version="1.26.400.0"; Manager="winget"; Source="winget"; Group="System & Hardware"; Tags=@("winget", "msix", "package-manager") }

    # --- Gaming & Emulation ---
    [PSCustomObject]@{ Id="Valve.Steam"; Name="Steam"; Version="2.10.91.91"; Manager="winget"; Source="winget"; Group="Gaming & Emulation"; Tags=@("games", "store", "launcher") }
    [PSCustomObject]@{ Id="EpicGames.EpicGamesLauncher"; Name="Epic Games Launcher"; Version="1.3.150.0"; Manager="winget"; Source="winget"; Group="Gaming & Emulation"; Tags=@("games", "store", "launcher") }
    [PSCustomObject]@{ Id="GOG.Galaxy"; Name="GOG GALAXY"; Version="2.0.86.13"; Manager="winget"; Source="winget"; Group="Gaming & Emulation"; Tags=@("games", "drm-free", "launcher") }
    [PSCustomObject]@{ Id="Blizzard.BattleNet"; Name="Battle.net Setup"; Version="1.18.12.3160"; Manager="winget"; Source="winget"; Group="Gaming & Emulation"; Tags=@("games", "blizzard", "launcher") }
    [PSCustomObject]@{ Id="ElectronicArts.Origin"; Name="Origin"; Version="10.5.129.55742"; Manager="winget"; Source="winget"; Group="Gaming & Emulation"; Tags=@("games", "ea", "launcher") }
    [PSCustomObject]@{ Id="Ubisoft.Connect"; Name="Ubisoft Connect"; Version="165.2.0.12833"; Manager="winget"; Source="winget"; Group="Gaming & Emulation"; Tags=@("games", "ubisoft", "launcher") }
    [PSCustomObject]@{ Id="Mojang.MinecraftLauncher"; Name="Minecraft Launcher"; Version="2.0.0.0"; Manager="winget"; Source="winget"; Group="Gaming & Emulation"; Tags=@("games", "minecraft", "sandbox") }
    [PSCustomObject]@{ Id="Google.PlayGames"; Name="Google Play Games"; Version="26.5.27.1"; Manager="winget"; Source="winget"; Group="Gaming & Emulation"; Tags=@("games", "android", "pc") }
    [PSCustomObject]@{ Id="Libretro.RetroArch"; Name="RetroArch"; Version="1.21.0"; Manager="winget"; Source="winget"; Group="Gaming & Emulation"; Tags=@("emulator", "retro", "console") }
    [PSCustomObject]@{ Id="PPSSPPTeam.PPSSPP"; Name="PPSSPP"; Version="1.19.3"; Manager="winget"; Source="winget"; Group="Gaming & Emulation"; Tags=@("emulator", "psp", "console") }

    # --- Runtimes & Redistributables ---
    [PSCustomObject]@{ Id="abbodi1406.vcredist"; Name="Visual C++ Redistributable AIO"; Version="0.107.0"; Manager="winget"; Source="winget"; Group="Runtimes & Libraries"; Tags=@("vcredist", "aio", "runtime") }
    [PSCustomObject]@{ Id="Microsoft.VCRedist.2015+.x64"; Name="Microsoft Visual C++ v14 Redistributable (x64)"; Version="14.52.37029.0"; Manager="winget"; Source="winget"; Group="Runtimes & Libraries"; Tags=@("vcredist", "x64", "runtime") }
    [PSCustomObject]@{ Id="Microsoft.VCRedist.2015+.x86"; Name="Microsoft Visual C++ v14 Redistributable (x86)"; Version="14.52.37029.0"; Manager="winget"; Source="winget"; Group="Runtimes & Libraries"; Tags=@("vcredist", "x86", "runtime") }
    [PSCustomObject]@{ Id="Microsoft.VCRedist.2013.x64"; Name="Microsoft Visual C++ 2013 Redistributable (x64)"; Version="12.0.40664.0"; Manager="winget"; Source="winget"; Group="Runtimes & Libraries"; Tags=@("vcredist", "x64", "runtime") }
    [PSCustomObject]@{ Id="Microsoft.VCRedist.2013.x86"; Name="Microsoft Visual C++ 2013 Redistributable (x86)"; Version="12.0.40664.0"; Manager="winget"; Source="winget"; Group="Runtimes & Libraries"; Tags=@("vcredist", "x86", "runtime") }
    [PSCustomObject]@{ Id="Microsoft.VCRedist.2012.x64"; Name="Microsoft Visual C++ 2012 Redistributable (x64)"; Version="11.0.61030.0"; Manager="winget"; Source="winget"; Group="Runtimes & Libraries"; Tags=@("vcredist", "x64", "runtime") }
    [PSCustomObject]@{ Id="Microsoft.VCRedist.2012.x86"; Name="Microsoft Visual C++ 2012 Redistributable (x86)"; Version="11.0.61030.0"; Manager="winget"; Source="winget"; Group="Runtimes & Libraries"; Tags=@("vcredist", "x86", "runtime") }
    [PSCustomObject]@{ Id="Microsoft.VCRedist.2010.x64"; Name="Microsoft Visual C++ 2010 x64 Redistributable"; Version="10.0.40219"; Manager="winget"; Source="winget"; Group="Runtimes & Libraries"; Tags=@("vcredist", "x64", "runtime") }
    [PSCustomObject]@{ Id="Microsoft.VCRedist.2010.x86"; Name="Microsoft Visual C++ 2010 x86 Redistributable"; Version="10.0.40219"; Manager="winget"; Source="winget"; Group="Runtimes & Libraries"; Tags=@("vcredist", "x86", "runtime") }
    [PSCustomObject]@{ Id="Microsoft.VCRedist.2008.x64"; Name="Microsoft Visual C++ 2008 Redistributable - x64"; Version="9.0.30729.6161"; Manager="winget"; Source="winget"; Group="Runtimes & Libraries"; Tags=@("vcredist", "x64", "runtime") }
    [PSCustomObject]@{ Id="Microsoft.VCRedist.2008.x86"; Name="Microsoft Visual C++ 2008 Redistributable - x86"; Version="9.0.30729.6161"; Manager="winget"; Source="winget"; Group="Runtimes & Libraries"; Tags=@("vcredist", "x86", "runtime") }
    [PSCustomObject]@{ Id="Microsoft.VCRedist.2005.x64"; Name="Microsoft Visual C++ 2005 Redistributable (x64)"; Version="8.0.61000"; Manager="winget"; Source="winget"; Group="Runtimes & Libraries"; Tags=@("vcredist", "x64", "runtime") }
    [PSCustomObject]@{ Id="Microsoft.VCRedist.2005.x86"; Name="Microsoft Visual C++ 2005 Redistributable"; Version="8.0.61001"; Manager="winget"; Source="winget"; Group="Runtimes & Libraries"; Tags=@("vcredist", "x86", "runtime") }
    [PSCustomObject]@{ Id="Microsoft.VCLibs.Desktop.14"; Name="Microsoft Visual C++ 2015 UWP Desktop Runtime Package"; Version="14.0.33728.0"; Manager="winget"; Source="winget"; Group="Runtimes & Libraries"; Tags=@("uwp", "runtime", "windows") }
    [PSCustomObject]@{ Id="Microsoft.VSTOR"; Name="Microsoft Visual Studio 2010 Tools for Office Runtime"; Version="10.0.60917"; Manager="winget"; Source="winget"; Group="Runtimes & Libraries"; Tags=@("office", "vsto", "runtime") }
    [PSCustomObject]@{ Id="Microsoft.DotNet.DesktopRuntime.9"; Name="Microsoft .NET Windows Desktop Runtime 9.0"; Version="9.0.7"; Manager="winget"; Source="winget"; Group="Runtimes & Libraries"; Tags=@("dotnet", "desktop", "runtime") }
    [PSCustomObject]@{ Id="Microsoft.DotNet.DesktopRuntime.8"; Name="Microsoft .NET Windows Desktop Runtime 8.0"; Version="8.0.18"; Manager="winget"; Source="winget"; Group="Runtimes & Libraries"; Tags=@("dotnet", "desktop", "runtime") }
    [PSCustomObject]@{ Id="Microsoft.DotNet.DesktopRuntime.7"; Name="Microsoft .NET Windows Desktop Runtime 7.0"; Version="7.0.20"; Manager="winget"; Source="winget"; Group="Runtimes & Libraries"; Tags=@("dotnet", "desktop", "runtime") }
    [PSCustomObject]@{ Id="Microsoft.DotNet.DesktopRuntime.6"; Name="Microsoft .NET Windows Desktop Runtime 6.0"; Version="6.0.36"; Manager="winget"; Source="winget"; Group="Runtimes & Libraries"; Tags=@("dotnet", "desktop", "runtime") }
    [PSCustomObject]@{ Id="Microsoft.DotNet.DesktopRuntime.5"; Name="Microsoft .NET Windows Desktop Runtime 5.0"; Version="5.0.17"; Manager="winget"; Source="winget"; Group="Runtimes & Libraries"; Tags=@("dotnet", "desktop", "runtime") }
    [PSCustomObject]@{ Id="Microsoft.DotNet.DesktopRuntime.3_1"; Name="Microsoft .NET Windows Desktop Runtime 3.1"; Version="3.1.32"; Manager="winget"; Source="winget"; Group="Runtimes & Libraries"; Tags=@("dotnet", "desktop", "runtime") }
    [PSCustomObject]@{ Id="Microsoft.DotNet.Runtime.9"; Name="Microsoft .NET Runtime 9.0"; Version="9.0.7"; Manager="winget"; Source="winget"; Group="Runtimes & Libraries"; Tags=@("dotnet", "cli", "runtime") }
    [PSCustomObject]@{ Id="Microsoft.DotNet.Runtime.8"; Name="Microsoft .NET Runtime 8.0"; Version="8.0.18"; Manager="winget"; Source="winget"; Group="Runtimes & Libraries"; Tags=@("dotnet", "cli", "runtime") }
    [PSCustomObject]@{ Id="Microsoft.DotNet.Runtime.7"; Name="Microsoft .NET Runtime 7.0"; Version="7.0.20"; Manager="winget"; Source="winget"; Group="Runtimes & Libraries"; Tags=@("dotnet", "cli", "runtime") }
    [PSCustomObject]@{ Id="Microsoft.DotNet.Runtime.6"; Name="Microsoft .NET Runtime 6.0"; Version="6.0.36"; Manager="winget"; Source="winget"; Group="Runtimes & Libraries"; Tags=@("dotnet", "cli", "runtime") }
    [PSCustomObject]@{ Id="Microsoft.DotNet.Runtime.5"; Name="Microsoft .NET Runtime 5.0"; Version="5.0.17"; Manager="winget"; Source="winget"; Group="Runtimes & Libraries"; Tags=@("dotnet", "cli", "runtime") }
    [PSCustomObject]@{ Id="Microsoft.DotNet.Runtime.3_1"; Name="Microsoft .NET Runtime 3.1"; Version="3.1.32"; Manager="winget"; Source="winget"; Group="Runtimes & Libraries"; Tags=@("dotnet", "cli", "runtime") }
    [PSCustomObject]@{ Id="Microsoft.DotNet.SDK.3_1"; Name="Microsoft .NET SDK 3.1"; Version="3.1.426"; Manager="winget"; Source="winget"; Group="Runtimes & Libraries"; Tags=@("dotnet", "sdk", "development") }
    [PSCustomObject]@{ Id="Oracle.JavaRuntimeEnvironment"; Name="Java 8"; Version="8.0.4610.11"; Manager="winget"; Source="winget"; Group="Runtimes & Libraries"; Tags=@("java", "jre", "runtime") }
    [PSCustomObject]@{ Id="Microsoft.XNARedist"; Name="Microsoft XNA Framework Redistributable Refresh"; Version="4.0.30901.0"; Manager="winget"; Source="winget"; Group="Runtimes & Libraries"; Tags=@("xna", "gaming", "runtime") }
)

# ==============================================================================
# CURATED ONE-CLICK PRESET PROFILES
# ==============================================================================
$PresetProfiles = @{
    "FreshWindows" = @(
        "Google.Chrome",
        "7zip.7zip",
        "Bitwarden.Bitwarden",
        "Microsoft.PowerToys",
        "UniKey.UniKey",
        "VideoLAN.VLC",
        "SumatraPDF.SumatraPDF",
        "abbodi1406.vcredist"
    )
    "DevWorkstation" = @(
        "Microsoft.VisualStudioCode",
        "Git.Git",
        "GitHub.GitHubDesktop",
        "Microsoft.WindowsTerminal",
        "Docker.DockerDesktop",
        "Microsoft.WSL",
        "OpenJS.NodeJS.LTS",
        "astral-sh.uv",
        "DBeaver.DBeaver.Community",
        "Postman.Postman",
        "Notepad++.Notepad++",
        "Anthropic.ClaudeCode"
    )
    "MediaCreators" = @(
        "VideoLAN.VLC",
        "OBSProject.OBSStudio",
        "Gyan.FFmpeg",
        "HandBrake.HandBrake",
        "GIMP.GIMP.3",
        "Inkscape.Inkscape",
        "Audacity.Audacity",
        "DuongDieuPhap.ImageGlass",
        "9MVZQVXJBQ9V",
        "9N4D0MSMP0PT",
        "9PG2DK419DRG",
        "9PMMSR1CGPWG"
    )
    "SecurityNet" = @(
        "Bitwarden.Bitwarden",
        "KeePassXCTeam.KeePassXC",
        "ente-io.auth-desktop",
        "IDRIX.VeraCrypt",
        "Tailscale.Tailscale",
        "WireGuard.WireGuard",
        "RustDesk.RustDesk",
        "Famatech.AdvancedIPScanner"
    )
}

# Build Lookup Dictionary for Known Metadata
$CatalogLookup = @{}
foreach ($item in $DefaultCatalog) {
    $CatalogLookup[$item.Id.ToLower()] = $item
}

# ==============================================================================
# SAFETY HELPERS FOR GENERATED SCRIPTS
# ==============================================================================
# Package IDs that are safe to place in a generated script (winget, msstore, pip, choco, scoop).
# Allows IDs such as "Notepad++.Notepad++", "Microsoft.VCRedist.2015+.x64", "9NQ7512CXL7T".
$Script:SafeIdPattern = '^[A-Za-z0-9][A-Za-z0-9._+\-]*$'

function Test-PackageIdSafe {
    <#
    .SYNOPSIS
    Return $true when a package ID only uses characters that are safe in a generated script.
    #>
    param([AllowNull()][AllowEmptyString()][string]$Id)
    return (-not [string]::IsNullOrWhiteSpace($Id)) -and ($Id -match $Script:SafeIdPattern)
}

function ConvertTo-PsSingleQuoted {
    <#
    .SYNOPSIS
    Turn any text into a PowerShell single-quoted string literal ("Thio's" -> 'Thio''s').
    #>
    param([AllowNull()][AllowEmptyString()][string]$Text)
    return "'" + ([string]$Text -replace "'", "''") + "'"
}

# Active ObservableCollection for Live UI Binding
$Apps = New-Object System.Collections.ObjectModel.ObservableCollection[PSObject]

function New-AppViewModel {
    param(
        [string]$Id,
        [string]$Name,
        [string]$Version = "Unknown",
        [string]$Manager = "winget",
        [string]$Source = "winget",
        [string]$Group = "",
        [string[]]$Tags = @(),
        [bool]$IsSelected = $false
    )

    $key = $Id.ToLower()
    if ($CatalogLookup.ContainsKey($key)) {
        $known = $CatalogLookup[$key]
        if ([string]::IsNullOrWhiteSpace($Group)) { $Group = $known.Group }
        if ($Tags.Count -eq 0) { $Tags = $known.Tags }
        if ([string]::IsNullOrWhiteSpace($Name)) { $Name = $known.Name }
    }
    else {
        $probe = "$Id $Name".ToLower()
        if ([string]::IsNullOrWhiteSpace($Group)) {
            $Group = switch -Regex ($probe) {
                "claude|anthropic|perplexity|openai|chatgpt|copilot|ollama" { "AI & Assistants"; break }
                "chrome|firefox|brave|edge|opera|vivaldi|browser|adguard" { "Browsers & Web"; break }
                "discord|telegram|zalo|teams|slack|zoom|thunderbird|mail|tutanota" { "Communication & Social"; break }
                "code|studio|git|docker|wsl|terminal|node|python|uv|sql|postgres|postman|fiddler|dev|pip|antigravity" { "Development & IDEs"; break }
                "bitwarden|keepass|protonpass|cryptomator|veracrypt|auth|portmaster|vpn" { "Security & Privacy"; break }
                "tailscale|netbird|wireguard|dns|scanner|rustdesk|parsec|ultraviewer|torrent|download" { "Networking & Remote Access"; break }
                "vlc|codec|music|audio|spotify|audacity|obs|kdenlive|ffmpeg|handbrake|blender|gimp|inkscape|photo|image|video" { "Multimedia & Graphics"; break }
                "office|libreoffice|obsidian|pandoc|typst|pdf|calibre|kindle|ebook" { "Office & Documents"; break }
                "powertoys|autohotkey|espanso|ditto|everything|listary|files|unikey|bionic" { "Productivity & Desktop"; break }
                "7zip|winrar|backup|rclone|onedrive|drive|treesize|partition|ventoy|burn" { "Storage & Backup"; break }
                "sysinternals|uninstall|startup|mem|hwinfo|aida64|cpu-z|gpu-z|crystaldisk|occt|fancontrol|virtualbox" { "System & Hardware"; break }
                "steam|epic|gog|battle|origin|ubisoft|minecraft|game|retroarch|ppsspp" { "Gaming & Emulation"; break }
                "vcredist|dotnet|runtime|redist|java|xna|vclibs" { "Runtimes & Libraries"; break }
                default { "Imported / Uncategorized" }
            }
        }
        if ($Tags.Count -eq 0) {
            $autoTags = @("imported")
            if (-not [string]::IsNullOrWhiteSpace($Source)) { $autoTags += $Source.ToLower() }
            if (-not [string]::IsNullOrWhiteSpace($Manager) -and $Manager.ToLower() -ne $Source.ToLower()) { $autoTags += $Manager.ToLower() }
            $Tags = $autoTags
        }
    }

    if ([string]::IsNullOrWhiteSpace($Name)) { $Name = $Id }

    return [PSCustomObject]@{
        Id            = $Id
        Name          = $Name
        Version       = $Version
        Manager       = $Manager
        Source        = $Source
        Group         = $Group
        Tags          = $Tags
        TagsDisplay   = ($Tags -join ", ")
        IsSelected    = $IsSelected
        InstallStatus = "Checking..."
        StatusColor   = "#6B7280"
    }
}

# Load Initial Default Catalog
foreach ($item in $DefaultCatalog) {
    $Apps.Add((New-AppViewModel -Id $item.Id -Name $item.Name -Version $item.Version -Manager $item.Manager -Source $item.Source -Group $item.Group -Tags $item.Tags))
}

# Helper Function to Build Install Script Lines (Includes winget bootstrap)
function Get-InstallScriptContent {
    param(
        [array]$SelectedList,
        [switch]$Silent
    )

    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("# Generated by $ScriptName v$ScriptVersion on $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')")
    $lines.Add("# Selected Packages: $($SelectedList.Count)")
    $lines.Add("")
    $lines.Add('$ErrorActionPreference = ''Continue''')
    $lines.Add('$ProgressPreference = ''SilentlyContinue''')
    $lines.Add('$logPath = Join-Path $env:TEMP ("BatchInstall_{0}.log" -f (Get-Date -Format ''yyyyMMdd_HHmmss''))')
    $lines.Add('try { Start-Transcript -Path $logPath -Append | Out-Null } catch {}')
    $lines.Add("")
    $lines.Add($BootstrapWingetCode)
    $lines.Add("")
    $lines.Add('if (-not (Ensure-WingetInstalled)) {')
    $lines.Add('    Write-Host ''Aborting installation because winget is unavailable.'' -ForegroundColor Red')
    $lines.Add('    try { Stop-Transcript | Out-Null } catch {}')
    $lines.Add('    exit 1')
    $lines.Add('}')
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
        [switch]$IsWinget
    )
    $c = if ($null -eq $Code) { 0 } else { [int]$Code }
    if ($IsWinget -and $wingetOkCodes.ContainsKey($c)) { $status = $wingetOkCodes[$c]; $ok = $true }
    elseif ($c -eq 0) { $status = 'Installed'; $ok = $true }
    else { $status = ('Failed (exit {0} / 0x{1:X8})' -f $c, $c); $ok = $false }

    $color = if ($ok) { 'Green' } else { 'Red' }
    Write-Host ('    -> {0}' -f $status) -ForegroundColor $color
    $results.Add([PSCustomObject]@{ Name = $Name; Id = $Id; Result = $status; Ok = $ok })
}
'@)
    $lines.Add("")

    # winget / msstore packages first, so pip, choco and scoop can use tools installed by winget
    $ordered = @($SelectedList | Where-Object { ([string]$_.Manager).ToLower() -eq 'winget' }) +
               @($SelectedList | Where-Object { ([string]$_.Manager).ToLower() -ne 'winget' })

    foreach ($app in $ordered) {
        if (-not (Test-PackageIdSafe $app.Id)) {
            $lines.Add("Write-Host $(ConvertTo-PsSingleQuoted ('Skipped package with unsafe ID: ' + $app.Id)) -ForegroundColor Red")
            $lines.Add("")
            continue
        }

        $nameLit = ConvertTo-PsSingleQuoted $app.Name
        $idLit   = ConvertTo-PsSingleQuoted $app.Id
        $mgr = ([string]$app.Manager).ToLower()
        $src = ([string]$app.Source).ToLower()

        $lines.Add("Write-StepHeader -Name $nameLit -Id $idLit")
        if ($mgr -eq "pip" -or $mgr -eq "choco" -or $mgr -eq "chocolatey" -or $mgr -eq "scoop") {
            $command = switch ($mgr) {
                "pip"   { "Invoke-Pip -PipArgs @('install', '--upgrade', '--disable-pip-version-check', $idLit)" }
                "scoop" { "scoop install $idLit" }
                default { if ($Silent) { "choco install $idLit -y" } else { "choco install $idLit" } }
            }
            $lines.Add('$stepCode = 0')
            $lines.Add("try { Update-SessionPath; `$global:LASTEXITCODE = 0; $command; `$stepCode = `$LASTEXITCODE }")
            $lines.Add("catch { Write-Host ('    [X] ' + `$_.Exception.Message) -ForegroundColor Red; `$stepCode = -1 }")
            $lines.Add("Add-StepResult -Name $nameLit -Id $idLit -Code `$stepCode")
        }
        else {
            # winget runs as a top-level statement so its progress bar draws straight to the console
            $sourceName = if ($src -eq "msstore") { "msstore" } else { "winget" }
            $silentFlag = if ($Silent) { " --silent --disable-interactivity" } else { "" }
            $lines.Add('$global:LASTEXITCODE = 0')
            $lines.Add("winget install --id $idLit --exact --source $sourceName$silentFlag --accept-package-agreements --accept-source-agreements")
            $lines.Add("Add-StepResult -Name $nameLit -Id $idLit -Code `$LASTEXITCODE -IsWinget")
        }
        $lines.Add("")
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

# WPF XAML Definition
[xml]$XAML = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="$ScriptName v$ScriptVersion" Height="760" Width="1200"
        WindowStartupLocation="CenterScreen" Background="#F3F4F6" FontFamily="Segoe UI">
    <Grid Margin="15">
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>

        <!-- Header -->
        <Grid Grid.Row="0" Margin="0,0,0,10">
            <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="Auto"/>
            </Grid.ColumnDefinitions>
            <StackPanel Grid.Column="0">
                <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                    <TextBlock Text="$ScriptName" FontSize="22" FontWeight="Bold" Foreground="#111827"/>
                    <Border Background="#DBEAFE" CornerRadius="4" Padding="8,2" Margin="10,0,0,0" VerticalAlignment="Center">
                        <TextBlock Text="v$ScriptVersion" FontSize="12" FontWeight="Bold" Foreground="#1D4ED8"/>
                    </Border>
                </StackPanel>
                <TextBlock Text="Search, filter by group, tag, or install state, apply one-click presets, or import/export UniGetUI JSON lists." FontSize="13" Foreground="#4B5563" Margin="0,2,0,0"/>
            </StackPanel>
            <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
                <Button x:Name="BtnRefreshInstalled" Content="Refresh Status" Height="36" Padding="14,0" Margin="0,0,8,0"
                        Background="White" Foreground="#1F2937" FontWeight="SemiBold" FontSize="13" BorderBrush="#D1D5DB" Cursor="Hand"/>
                <Button x:Name="BtnImport" Content="Import JSON..." Height="36" Padding="16,0" Margin="0,0,8,0"
                        Background="White" Foreground="#1F2937" FontWeight="SemiBold" FontSize="13" BorderBrush="#D1D5DB" Cursor="Hand"/>
                <Button x:Name="BtnAbout" Content="About" Height="36" Padding="16,0"
                        Background="White" Foreground="#374151" FontWeight="SemiBold" FontSize="13" BorderBrush="#D1D5DB" Cursor="Hand"/>
            </StackPanel>
        </Grid>

        <!-- One-Click Preset Bar -->
        <Border Grid.Row="1" Background="#EFF6FF" CornerRadius="6" Padding="10,8" BorderBrush="#BFDBFE" BorderThickness="1" Margin="0,0,0,10">
            <Grid>
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>
                <TextBlock Grid.Column="0" Text="Quick Presets:" FontSize="12" FontWeight="Bold" Foreground="#1E40AF" VerticalAlignment="Center" Margin="2,0,12,0"/>
                <WrapPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
                    <Button x:Name="BtnPresetFresh" Content="Fresh Windows Setup" Height="28" Padding="12,0" Margin="0,0,8,0"
                            Background="White" Foreground="#1E3A8A" FontWeight="SemiBold" FontSize="12" BorderBrush="#93C5FD" Cursor="Hand"/>
                    <Button x:Name="BtnPresetDev" Content="Dev Workstation" Height="28" Padding="12,0" Margin="0,0,8,0"
                            Background="White" Foreground="#1E3A8A" FontWeight="SemiBold" FontSize="12" BorderBrush="#93C5FD" Cursor="Hand"/>
                    <Button x:Name="BtnPresetMedia" Content="Media &amp; Creators" Height="28" Padding="12,0" Margin="0,0,8,0"
                            Background="White" Foreground="#1E3A8A" FontWeight="SemiBold" FontSize="12" BorderBrush="#93C5FD" Cursor="Hand"/>
                    <Button x:Name="BtnPresetSecurity" Content="Security &amp; Networking" Height="28" Padding="12,0" Margin="0,0,8,0"
                            Background="White" Foreground="#1E3A8A" FontWeight="SemiBold" FontSize="12" BorderBrush="#93C5FD" Cursor="Hand"/>
                </WrapPanel>
                <CheckBox x:Name="ChkSkipInstalledPreset" Grid.Column="2" Content="Skip already installed" IsChecked="True"
                          VerticalAlignment="Center" FontSize="12" Foreground="#1E3A8A" FontWeight="SemiBold"/>
            </Grid>
        </Border>

        <!-- Filter & Search Bar -->
        <Border Grid.Row="2" Background="White" CornerRadius="6" Padding="12" BorderBrush="#E5E7EB" BorderThickness="1" Margin="0,0,0,10">
            <Grid>
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="2*"/>
                    <ColumnDefinition Width="10"/>
                    <ColumnDefinition Width="1.2*"/>
                    <ColumnDefinition Width="10"/>
                    <ColumnDefinition Width="1.1*"/>
                    <ColumnDefinition Width="10"/>
                    <ColumnDefinition Width="1*"/>
                    <ColumnDefinition Width="10"/>
                    <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>

                <StackPanel Grid.Column="0">
                    <TextBlock Text="Search (Name, ID, Tag)" FontSize="11" FontWeight="SemiBold" Foreground="#374151" Margin="0,0,0,4"/>
                    <TextBox x:Name="TxtSearch" Height="32" Padding="8,5" VerticalContentAlignment="Center" BorderBrush="#D1D5DB"/>
                </StackPanel>

                <StackPanel Grid.Column="2">
                    <TextBlock Text="Filter by Group" FontSize="11" FontWeight="SemiBold" Foreground="#374151" Margin="0,0,0,4"/>
                    <ComboBox x:Name="CmbGroup" Height="32" VerticalContentAlignment="Center" Padding="8,4"/>
                </StackPanel>

                <StackPanel Grid.Column="4">
                    <TextBlock Text="Filter by Tag" FontSize="11" FontWeight="SemiBold" Foreground="#374151" Margin="0,0,0,4"/>
                    <ComboBox x:Name="CmbTag" Height="32" VerticalContentAlignment="Center" Padding="8,4"/>
                </StackPanel>

                <StackPanel Grid.Column="6">
                    <TextBlock Text="Filter by Status" FontSize="11" FontWeight="SemiBold" Foreground="#374151" Margin="0,0,0,4"/>
                    <ComboBox x:Name="CmbStatus" Height="32" VerticalContentAlignment="Center" Padding="8,4"/>
                </StackPanel>

                <Button x:Name="BtnReset" Grid.Column="8" Content="Reset Filters" Height="32" Padding="14,0" VerticalAlignment="Bottom"
                        Background="#F9FAFB" BorderBrush="#D1D5DB" Cursor="Hand"/>
            </Grid>
        </Border>

        <!-- DataGrid -->
        <Border Grid.Row="3" Background="White" CornerRadius="6" BorderBrush="#E5E7EB" BorderThickness="1">
            <DataGrid x:Name="GridApps" AutoGenerateColumns="False" CanUserAddRows="False" CanUserDeleteRows="False"
                      HeadersVisibility="Column" GridLinesVisibility="Horizontal" HorizontalGridLinesBrush="#F3F4F6"
                      RowHeight="34" Background="White" BorderThickness="0" SelectionMode="Single" AlternatingRowBackground="#FAFAFA">
                <DataGrid.Columns>
                    <DataGridTemplateColumn Width="45">
                        <DataGridTemplateColumn.Header>
                            <CheckBox x:Name="ChkHeaderSelect" ToolTip="Select / Deselect Visible"/>
                        </DataGridTemplateColumn.Header>
                        <DataGridTemplateColumn.CellTemplate>
                            <DataTemplate>
                                <CheckBox IsChecked="{Binding IsSelected, Mode=TwoWay, UpdateSourceTrigger=PropertyChanged}"
                                          HorizontalAlignment="Center" VerticalAlignment="Center"/>
                            </DataTemplate>
                        </DataGridTemplateColumn.CellTemplate>
                    </DataGridTemplateColumn>
                    <DataGridTextColumn Header="Application Name" Binding="{Binding Name}" Width="230" IsReadOnly="True" FontWeight="SemiBold"/>
                    <DataGridTemplateColumn Header="Status" Width="115" IsReadOnly="True">
                        <DataGridTemplateColumn.CellTemplate>
                            <DataTemplate>
                                <TextBlock Text="{Binding InstallStatus}" Foreground="{Binding StatusColor}"
                                           FontWeight="SemiBold" VerticalAlignment="Center" Margin="6,0"/>
                            </DataTemplate>
                        </DataGridTemplateColumn.CellTemplate>
                    </DataGridTemplateColumn>
                    <DataGridTextColumn Header="Group" Binding="{Binding Group}" Width="175" IsReadOnly="True"/>
                    <DataGridTextColumn Header="Tags" Binding="{Binding TagsDisplay}" Width="195" IsReadOnly="True" Foreground="#4B5563"/>
                    <DataGridTextColumn Header="Package ID" Binding="{Binding Id}" Width="*" IsReadOnly="True" Foreground="#6B7280"/>
                    <DataGridTextColumn Header="Version" Binding="{Binding Version}" Width="100" IsReadOnly="True" Foreground="#6B7280"/>
                    <DataGridTextColumn Header="Source" Binding="{Binding Source}" Width="70" IsReadOnly="True"/>
                </DataGrid.Columns>
            </DataGrid>
        </Border>

        <!-- Footer Actions -->
        <Grid Grid.Row="4" Margin="0,12,0,0">
            <Grid.ColumnDefinitions>
                <ColumnDefinition Width="Auto"/>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="Auto"/>
            </Grid.ColumnDefinitions>

            <StackPanel Grid.Column="0" Orientation="Horizontal">
                <Button x:Name="BtnSelectVisible" Content="Select Visible" Height="36" Padding="14,0" Margin="0,0,8,0" Background="White" BorderBrush="#D1D5DB" Cursor="Hand"/>
                <Button x:Name="BtnDeselectAll" Content="Clear All Selections" Height="36" Padding="14,0" Background="White" BorderBrush="#D1D5DB" Cursor="Hand"/>
            </StackPanel>

            <TextBlock x:Name="TxtStatus" Grid.Column="1" VerticalAlignment="Center" HorizontalAlignment="Center"
                       FontSize="13" FontWeight="SemiBold" Foreground="#374151" Text="Showing 0 apps | 0 selected"/>

            <StackPanel Grid.Column="2" Orientation="Horizontal">
                <Button x:Name="BtnExport" Content="Export Selected..." Height="38" Padding="16,0" Margin="0,0,10,0"
                        Background="White" Foreground="#1F2937" FontWeight="SemiBold" FontSize="13" BorderBrush="#D1D5DB" Cursor="Hand"/>
                <Button x:Name="BtnInstall" Content="Install Selected (0)" Height="38" Padding="20,0"
                        Background="#2563EB" Foreground="White" FontWeight="Bold" FontSize="14" BorderThickness="0" Cursor="Hand"/>
            </StackPanel>
        </Grid>
    </Grid>
</Window>
"@

# Load XAML
$Reader = (New-Object System.Xml.XmlNodeReader $XAML)
$Window = [Windows.Markup.XamlReader]::Load($Reader)

# Bind Controls
$TxtSearch              = $Window.FindName("TxtSearch")
$CmbGroup               = $Window.FindName("CmbGroup")
$CmbTag                 = $Window.FindName("CmbTag")
$CmbStatus              = $Window.FindName("CmbStatus")
$BtnReset               = $Window.FindName("BtnReset")
$GridApps               = $Window.FindName("GridApps")
$ChkHeaderSelect        = $Window.FindName("ChkHeaderSelect")
$BtnSelectVisible       = $Window.FindName("BtnSelectVisible")
$BtnDeselectAll         = $Window.FindName("BtnDeselectAll")
$TxtStatus              = $Window.FindName("TxtStatus")
$BtnRefreshInstalled    = $Window.FindName("BtnRefreshInstalled")
$BtnImport              = $Window.FindName("BtnImport")
$BtnAbout               = $Window.FindName("BtnAbout")
$BtnExport              = $Window.FindName("BtnExport")
$BtnInstall             = $Window.FindName("BtnInstall")
$BtnPresetFresh         = $Window.FindName("BtnPresetFresh")
$BtnPresetDev           = $Window.FindName("BtnPresetDev")
$BtnPresetMedia         = $Window.FindName("BtnPresetMedia")
$BtnPresetSecurity      = $Window.FindName("BtnPresetSecurity")
$ChkSkipInstalledPreset = $Window.FindName("ChkSkipInstalledPreset")

# Initialize Status Filter Dropdown
$CmbStatus.ItemsSource = @("All Statuses", "Not Installed", "Installed", "Unknown")
$CmbStatus.SelectedIndex = 0

# Rebuild Dropdown Lists Dynamically
function Refresh-FilterDropdowns {
    $prevGroup = $CmbGroup.SelectedItem
    $prevTag   = $CmbTag.SelectedItem

    $groups = @("All Groups") + ($Apps | ForEach-Object { $_.Group } | Select-Object -Unique | Sort-Object)
    $tags   = @("All Tags") + ($Apps | ForEach-Object { $_.Tags } | Select-Object -Unique | Sort-Object)

    $CmbGroup.ItemsSource = $groups
    $CmbGroup.SelectedItem = if ($groups -contains $prevGroup) { $prevGroup } else { "All Groups" }

    $CmbTag.ItemsSource = $tags
    $CmbTag.SelectedItem = if ($tags -contains $prevTag) { $prevTag } else { "All Tags" }
}

# Create CollectionView for Live Filtering
$CollectionView = [System.Windows.Data.CollectionViewSource]::GetDefaultView($Apps)
$GridApps.ItemsSource = $CollectionView

# Update Status Counter
function Update-Status {
    $visibleCount   = @($CollectionView).Count
    $selectedCount  = @($Apps | Where-Object { $_.IsSelected }).Count
    $installedCount = @($Apps | Where-Object { $_.InstallStatus -eq "Installed" }).Count
    $TxtStatus.Text = "Showing $visibleCount apps  |  $installedCount installed  |  $selectedCount selected"
    $BtnInstall.Content = "Install Selected ($selectedCount)"
    $BtnInstall.IsEnabled = ($selectedCount -gt 0)
    $BtnExport.IsEnabled  = ($selectedCount -gt 0)
}

# Async Background Check for Installed Packages (winget + pip)
$Script:ScanRunspace = $null
$Script:ScanAsyncResult = $null

function Start-InstalledAppsScan {
    if ($Script:ScanRunspace -and -not $Script:ScanAsyncResult.IsCompleted) { return }

    $BtnRefreshInstalled.IsEnabled = $false
    $BtnRefreshInstalled.Content = "Scanning..."
    foreach ($app in $Apps) {
        $app.InstallStatus = "Checking..."
        $app.StatusColor = "#6B7280"
    }
    $GridApps.Items.Refresh()

    $ps = [PowerShell]::Create()
    [void]$ps.AddScript({
        param([string]$AppsDir)

        $result = [PSCustomObject]@{
            WingetAvailable = $false
            PipAvailable    = $false
            Ids             = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            ListText        = ""
        }

        # --- winget: "winget export" gives exact IDs; "winget list" truncates long IDs when redirected
        $wingetCmd  = Get-Command winget.exe -ErrorAction SilentlyContinue
        $wingetPath = if ($wingetCmd) { $wingetCmd.Source }
                      elseif (Test-Path (Join-Path $AppsDir "winget.exe")) { Join-Path $AppsDir "winget.exe" }
                      else { $null }

        if ($wingetPath) {
            $result.WingetAvailable = $true
            $exportFile = Join-Path $env:TEMP ("winget_export_{0}.json" -f [guid]::NewGuid().ToString('N'))
            try {
                & $wingetPath export -o $exportFile --accept-source-agreements --disable-interactivity 2>&1 | Out-Null
                if (Test-Path $exportFile) {
                    $json = Get-Content -Path $exportFile -Raw -Encoding UTF8 | ConvertFrom-Json
                    foreach ($source in @($json.Sources)) {
                        foreach ($pkg in @($source.Packages)) {
                            if ($pkg.PackageIdentifier) { [void]$result.Ids.Add([string]$pkg.PackageIdentifier) }
                        }
                    }
                }
            } catch {}
            finally { Remove-Item -Path $exportFile -Force -ErrorAction SilentlyContinue }

            # Fallback when export fails (offline source, old winget): keep the raw list text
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
                    foreach ($pkg in @($pipJson | ConvertFrom-Json)) {
                        $n = [string]$pkg.name
                        [void]$result.Ids.Add($n)
                        [void]$result.Ids.Add(($n -replace '_', '-'))
                    }
                }
            } catch {}
        }

        return $result
    })
    [void]$ps.AddArgument((Join-Path $env:LOCALAPPDATA "Microsoft\WindowsApps"))

    $Script:ScanRunspace = $ps
    $Script:ScanAsyncResult = $ps.BeginInvoke()

    $timer = New-Object System.Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds(250)
    $timer.Add_Tick({
        if ($Script:ScanAsyncResult.IsCompleted) {
            $this.Stop()
            $scan = $null
            try {
                $scan = $Script:ScanRunspace.EndInvoke($Script:ScanAsyncResult) | Select-Object -First 1
            } catch {}
            finally {
                $Script:ScanRunspace.Dispose()
                $Script:ScanRunspace = $null
            }

            foreach ($app in $Apps) {
                $mgr = ([string]$app.Manager).ToLower()
                $canCheck = if ($null -eq $scan) { $false }
                            elseif ($mgr -eq 'pip') { $scan.PipAvailable }
                            elseif ($mgr -in @('choco', 'chocolatey', 'scoop')) { $false }
                            else { $scan.WingetAvailable }

                if (-not $canCheck) {
                    # Do not claim "Not Installed" when the package manager could not be asked
                    $app.InstallStatus = "Unknown"
                    $app.StatusColor   = "#B45309"
                    continue
                }

                $isFound = $scan.Ids.Contains([string]$app.Id)
                if (-not $isFound -and -not [string]::IsNullOrWhiteSpace($scan.ListText)) {
                    $idEscaped = [regex]::Escape([string]$app.Id)
                    $isFound = $scan.ListText -match "(?im)(?:^|\s)$idEscaped(?:$|\s)"
                }

                if ($isFound) {
                    $app.InstallStatus = "Installed"
                    $app.StatusColor   = "#15803D"
                }
                else {
                    $app.InstallStatus = "Not Installed"
                    $app.StatusColor   = "#6B7280"
                }
            }

            $BtnRefreshInstalled.IsEnabled = $true
            $BtnRefreshInstalled.Content = "Refresh Status"
            $CollectionView.Refresh()
            $GridApps.Items.Refresh()
            Update-Status
        }
    })
    $timer.Start()
}

# Apply Preset Profile Helper
function Invoke-PresetSelection {
    param(
        [string]$PresetKey,
        [string]$PresetLabel
    )

    $targetIds = $PresetProfiles[$PresetKey]
    if (-not $targetIds) { return }

    $skipInstalled = [bool]$ChkSkipInstalledPreset.IsChecked
    if ($skipInstalled -and @($Apps | Where-Object { $_.InstallStatus -eq "Checking..." }).Count -gt 0) {
        [System.Windows.MessageBox]::Show(
            "Still checking which apps are installed. Please try the preset again when the scan finishes.",
            "Scan In Progress",
            [System.Windows.MessageBoxButton]::OK,
            [System.Windows.MessageBoxImage]::Information
        ) | Out-Null
        return
    }
    $lookupSet = @{}
    foreach ($id in $targetIds) { $lookupSet[$id.ToLower()] = $true }

    # Reset filters so selected apps are clearly visible
    $TxtSearch.Text = ""
    $CmbGroup.SelectedIndex = 0
    $CmbTag.SelectedIndex = 0
    $CmbStatus.SelectedIndex = 0

    $matchedCount = 0
    $skippedCount = 0

    foreach ($app in $Apps) {
        if ($lookupSet.ContainsKey($app.Id.ToLower())) {
            if ($skipInstalled -and $app.InstallStatus -eq "Installed") {
                $app.IsSelected = $false
                $skippedCount++
            }
            else {
                $app.IsSelected = $true
                $matchedCount++
            }
        }
        else {
            $app.IsSelected = $false
        }
    }

    $CollectionView.Refresh()
    $GridApps.Items.Refresh()
    Update-Status

    if ($matchedCount -eq 0 -and $skippedCount -gt 0) {
        [System.Windows.MessageBox]::Show(
            "All $skippedCount application(s) in the '$PresetLabel' preset are already installed on this PC.",
            "Preset Already Installed",
            [System.Windows.MessageBoxButton]::OK,
            [System.Windows.MessageBoxImage]::Information
        ) | Out-Null
    }
}

# Filter Predicate
$CollectionView.Filter = {
    param($item)
    $searchText     = $TxtSearch.Text.Trim().ToLower()
    $selectedGroup  = $CmbGroup.SelectedItem
    $selectedTag    = $CmbTag.SelectedItem
    $selectedStatus = $CmbStatus.SelectedItem

    if ($selectedGroup -and $selectedGroup -ne "All Groups" -and $item.Group -ne $selectedGroup) {
        return $false
    }

    if ($selectedTag -and $selectedTag -ne "All Tags" -and ($item.Tags -notcontains $selectedTag)) {
        return $false
    }

    if ($selectedStatus -and $selectedStatus -ne "All Statuses" -and $item.InstallStatus -ne $selectedStatus) {
        return $false
    }

    if (-not [string]::IsNullOrWhiteSpace($searchText)) {
        $matchName  = $item.Name.ToLower().Contains($searchText)
        $matchId    = $item.Id.ToLower().Contains($searchText)
        $matchGroup = $item.Group.ToLower().Contains($searchText)
        $matchTag   = $item.TagsDisplay.ToLower().Contains($searchText)
        if (-not ($matchName -or $matchId -or $matchGroup -or $matchTag)) {
            return $false
        }
    }

    return $true
}

# Event Handlers
$TxtSearch.Add_TextChanged({ $CollectionView.Refresh(); Update-Status })
$CmbGroup.Add_SelectionChanged({ $CollectionView.Refresh(); Update-Status })
$CmbTag.Add_SelectionChanged({ $CollectionView.Refresh(); Update-Status })
$CmbStatus.Add_SelectionChanged({ $CollectionView.Refresh(); Update-Status })

$BtnReset.Add_Click({
    $TxtSearch.Text = ""
    $CmbGroup.SelectedIndex = 0
    $CmbTag.SelectedIndex = 0
    $CmbStatus.SelectedIndex = 0
    $CollectionView.Refresh()
    Update-Status
})

$BtnRefreshInstalled.Add_Click({ Start-InstalledAppsScan })

$BtnPresetFresh.Add_Click({ Invoke-PresetSelection -PresetKey "FreshWindows" -PresetLabel "Fresh Windows Setup" })
$BtnPresetDev.Add_Click({ Invoke-PresetSelection -PresetKey "DevWorkstation" -PresetLabel "Dev Workstation" })
$BtnPresetMedia.Add_Click({ Invoke-PresetSelection -PresetKey "MediaCreators" -PresetLabel "Media & Creators" })
$BtnPresetSecurity.Add_Click({ Invoke-PresetSelection -PresetKey "SecurityNet" -PresetLabel "Security & Networking" })

$BtnSelectVisible.Add_Click({
    foreach ($item in $CollectionView) { $item.IsSelected = $true }
    $GridApps.Items.Refresh()
    Update-Status
})

$ChkHeaderSelect.Add_Click({
    $state = [bool]$ChkHeaderSelect.IsChecked
    foreach ($item in $CollectionView) { $item.IsSelected = $state }
    $GridApps.Items.Refresh()
    Update-Status
})

$BtnDeselectAll.Add_Click({
    foreach ($item in $Apps) { $item.IsSelected = $false }
    $ChkHeaderSelect.IsChecked = $false
    $GridApps.Items.Refresh()
    Update-Status
})

$GridApps.AddHandler([System.Windows.Controls.Primitives.ToggleButton]::CheckedEvent, [System.Windows.RoutedEventHandler]{ Update-Status })
$GridApps.AddHandler([System.Windows.Controls.Primitives.ToggleButton]::UncheckedEvent, [System.Windows.RoutedEventHandler]{ Update-Status })

# About Dialog Execution
$BtnAbout.Add_Click({
    $wingetStatus = if (Test-WingetAvailable) {
        try {
            $ver = (& winget --version 2>$null)
            "Installed ($ver)"
        } catch { "Installed" }
    } else {
        "Not Installed"
    }

    $groupCount     = ($Apps | ForEach-Object { $_.Group } | Select-Object -Unique).Count
    $installedCount = @($Apps | Where-Object { $_.InstallStatus -eq "Installed" }).Count
    $selectedCount  = @($Apps | Where-Object { $_.IsSelected }).Count

    $aboutText = @"
$ScriptName
Version: $ScriptVersion ($ScriptReleaseDate)
Runtime: PowerShell $($PSVersionTable.PSVersion.ToString()) (WPF)

Environment & Catalog Summary:
- winget Status: $wingetStatus
- Total Catalog Packages: $($Apps.Count) apps across $groupCount groups
- Detected on System: $installedCount installed
- Currently Selected: $selectedCount app(s)

Capabilities:
- Live system installation detection (winget & pip)
- One-click curated preset profiles (Fresh Windows, Dev, Media, Security)
- Multi-criteria filtering (Keyword, Group, Tag, Install Status)
- Automatic winget detection & GitHub/MSIX bootstrap installer
- Dynamic UniGetUI v3 JSON import & standalone .ps1 script export
"@

    [System.Windows.MessageBox]::Show(
        $aboutText,
        "About $ScriptName",
        [System.Windows.MessageBoxButton]::OK,
        [System.Windows.MessageBoxImage]::Information
    ) | Out-Null
})

# Import JSON Execution
$BtnImport.Add_Click({
    $openDialog = New-Object Microsoft.Win32.OpenFileDialog
    $openDialog.Title = "Select UniGetUI JSON Export File"
    $openDialog.Filter = "JSON Files (*.json)|*.json|All Files (*.*)|*.*"

    if ($openDialog.ShowDialog() -eq $true) {
        try {
            $rawJson = Get-Content -Path $openDialog.FileName -Raw -Encoding UTF8 | ConvertFrom-Json
            if (-not $rawJson.packages) {
                throw "The selected JSON file does not contain a valid 'packages' array."
            }

            # Validate every entry BEFORE touching the current list
            $parsed  = New-Object System.Collections.Generic.List[object]
            $skipped = New-Object System.Collections.Generic.List[string]
            foreach ($pkg in @($rawJson.packages)) {
                $pkgId = [string]$pkg.Id
                if (-not (Test-PackageIdSafe $pkgId)) {
                    $skipped.Add($(if ([string]::IsNullOrWhiteSpace($pkgId)) { "<missing Id>" } else { $pkgId }))
                    continue
                }
                $parsed.Add([PSCustomObject]@{
                    Id      = $pkgId
                    Name    = [string]$pkg.Name
                    Version = $(if ($pkg.Version) { [string]$pkg.Version } else { "Unknown" })
                    Manager = $(if ($pkg.ManagerName) { [string]$pkg.ManagerName } else { "winget" })
                    Source  = $(if ($pkg.Source) { [string]$pkg.Source } else { "winget" })
                })
            }
            if ($parsed.Count -eq 0) {
                throw "No package in the file has a usable Id ($($skipped.Count) skipped)."
            }

            $modeChoice = [System.Windows.MessageBox]::Show(
                "Found $($parsed.Count) valid package(s) in JSON ($($skipped.Count) skipped).`n`n- Click YES to REPLACE the current list (and auto-select imported apps).`n- Click NO to MERGE new packages into the current list.`n- Click CANCEL to abort.",
                "Import Mode",
                [System.Windows.MessageBoxButton]::YesNoCancel,
                [System.Windows.MessageBoxImage]::Question
            )

            if ($modeChoice -eq [System.Windows.MessageBoxResult]::Cancel) { return }

            if ($modeChoice -eq [System.Windows.MessageBoxResult]::Yes) {
                $Apps.Clear()
                foreach ($p in $parsed) {
                    $Apps.Add((New-AppViewModel -Id $p.Id -Name $p.Name -Version $p.Version -Manager $p.Manager -Source $p.Source -IsSelected $true))
                }
            }
            elseif ($modeChoice -eq [System.Windows.MessageBoxResult]::No) {
                $existingIds = @{}
                foreach ($existing in $Apps) { $existingIds[$existing.Id.ToLower()] = $existing }

                foreach ($p in $parsed) {
                    $key = $p.Id.ToLower()
                    if ($existingIds.ContainsKey($key)) {
                        $existingIds[$key].IsSelected = $true
                        if ($p.Version -ne "Unknown") { $existingIds[$key].Version = $p.Version }
                    }
                    else {
                        $newApp = New-AppViewModel -Id $p.Id -Name $p.Name -Version $p.Version -Manager $p.Manager -Source $p.Source -IsSelected $true
                        $Apps.Add($newApp)
                        $existingIds[$key] = $newApp   # handles duplicate IDs inside the same file
                    }
                }
            }

            Refresh-FilterDropdowns
            $CollectionView.Refresh()
            $GridApps.Items.Refresh()
            Update-Status
            Start-InstalledAppsScan

            if ($skipped.Count -gt 0) {
                $preview = ($skipped | Select-Object -First 10) -join "`n"
                [System.Windows.MessageBox]::Show(
                    "$($skipped.Count) package(s) were skipped because their Id is missing or contains characters that are not allowed:`n`n$preview",
                    "Some Packages Skipped",
                    [System.Windows.MessageBoxButton]::OK,
                    [System.Windows.MessageBoxImage]::Warning
                ) | Out-Null
            }
        }
        catch {
            [System.Windows.MessageBox]::Show(
                "Failed to import JSON file:`n$($_.Exception.Message)",
                "Import Error",
                [System.Windows.MessageBoxButton]::OK,
                [System.Windows.MessageBoxImage]::Error
            ) | Out-Null
        }
    }
})

# Export Execution
$BtnExport.Add_Click({
    $selectedApps = @($Apps | Where-Object { $_.IsSelected })
    if ($selectedApps.Count -eq 0) { return }

    $saveDialog = New-Object Microsoft.Win32.SaveFileDialog
    $saveDialog.Title = "Export Selected Applications ($($selectedApps.Count) apps)"
    $saveDialog.Filter = "UniGetUI Export JSON (*.json)|*.json|Standalone Silent Install Script (*.ps1)|*.ps1"
    $saveDialog.FileName = "Selected-Apps-$(Get-Date -Format 'yyyyMMdd')"

    if ($saveDialog.ShowDialog() -eq $true) {
        $filePath = $saveDialog.FileName
        $ext = [System.IO.Path]::GetExtension($filePath).ToLower()

        if ($ext -eq ".json") {
            $pkgList = @()
            foreach ($app in $selectedApps) {
                $pkgList += [ordered]@{
                    Id          = $app.Id
                    Name        = $app.Name
                    Version     = $app.Version
                    Source      = $app.Source
                    ManagerName = $app.Manager
                }
            }

            $exportObject = [ordered]@{
                export_version = 3
                packages       = $pkgList
            }

            $exportObject | ConvertTo-Json -Depth 5 | Out-File -FilePath $filePath -Encoding UTF8
        }
        elseif ($ext -eq ".ps1") {
            $scriptContent = Get-InstallScriptContent -SelectedList $selectedApps -Silent
            $scriptContent | Out-File -FilePath $filePath -Encoding UTF8
        }

        [System.Windows.MessageBox]::Show(
            "Successfully exported $($selectedApps.Count) application(s) to:`n$filePath",
            "Export Complete",
            [System.Windows.MessageBoxButton]::OK,
            [System.Windows.MessageBoxImage]::Information
        ) | Out-Null
    }
})

# Install Execution
$BtnInstall.Add_Click({
    $selectedApps = @($Apps | Where-Object { $_.IsSelected })
    if ($selectedApps.Count -eq 0) { return }

    $confirm = [System.Windows.MessageBox]::Show(
        "Proceed to install $($selectedApps.Count) selected application(s) in a new PowerShell window?",
        "Confirm Batch Installation",
        [System.Windows.MessageBoxButton]::YesNo,
        [System.Windows.MessageBoxImage]::Question
    )

    if ($confirm -eq [System.Windows.MessageBoxResult]::Yes) {
        $scriptContent = Get-InstallScriptContent -SelectedList $selectedApps
        $tempScript = Join-Path $env:TEMP ("Run-BatchInstall_{0}.ps1" -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
        $scriptContent | Out-File -FilePath $tempScript -Encoding UTF8

        Start-Process powershell.exe -ArgumentList @('-NoProfile', '-NoExit', '-ExecutionPolicy', 'Bypass', '-File', "`"$tempScript`"")
    }
})

# Initialize Dropdowns, Scan Installed Apps & Launch
Refresh-FilterDropdowns
Update-Status
$Window.Add_ContentRendered({ Start-InstalledAppsScan })
$Window.ShowDialog() | Out-Null