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

