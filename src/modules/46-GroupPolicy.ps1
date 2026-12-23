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
            if (Test-Path -LiteralPath (Join-Path $sys 'Machine\registry.pol')) { $parts.Add((T 'Computer')) }
            if (Test-Path -LiteralPath (Join-Path $sys 'User\registry.pol')) { $parts.Add((T 'User')) }
            if (Test-Path -LiteralPath (Join-Path $sys 'Machine\microsoft\windows nt\SecEdit\GptTmpl.inf')) { $parts.Add((T 'Security')) }
            if (Test-Path -LiteralPath (Join-Path $sys 'Machine\microsoft\windows nt\Audit\audit.csv')) { $parts.Add((T 'Audit')) }
        }
        [PSCustomObject]@{
            Name        = $dir.Name
            Folder      = $dir.FullName
            GpoFolder   = $(if ($gpo) { $gpo.FullName } else { '' })
            Date        = $date
            DateText    = $date.ToString('yyyy-MM-dd HH:mm')
            Description = $description
            Computer    = $computer
            Contents    = $(if (-not $gpo) { (T 'Incomplete') } elseif ($parts.Count) { $parts -join ', ' } else { (T 'No settings') })
            IsComplete  = [bool]$gpo
        }
    }
}

# Runs elevated. All values come from a JSON file, so nothing is pasted into code.
# Job: Action (backup, restore), Lgpo, Folder, Description, GpoFolder, Exact, ResultPath
$PolicyWorkerCode = @'
param([string]$JobPath)
$ErrorActionPreference = 'Stop'
$host.UI.RawUI.WindowTitle = (T 'Local Group Policy - Winsoft')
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
    if (Test-Path -LiteralPath $dest) { throw (T 'The folder {0} already exists.' $dest) }
    $null = New-Item -ItemType Directory -Path $dest -Force
    $clean = ($Description -replace '["\r\n]', ' ').Trim().TrimEnd('\')
    if (-not $clean) { $clean = (T 'Backup {0}' $name) }
    Write-Host (T 'Backing up to {0}' $dest) -ForegroundColor Yellow
    $code = Invoke-Lgpo -LgpoArgs @('/b', $dest, '/n', $clean) -Log (Join-Path $dest 'lgpo_backup.log')
    if ($code -ne 0) { throw (T 'LGPO backup failed with exit code {0}. See lgpo_backup.log in {1}' $code $dest) }
    if (-not (Get-ChildItem -LiteralPath $dest -Directory -Filter '{*}')) { throw (T 'LGPO made no backup folder in {0}' $dest) }
    $info = @($clean, "Computer : $env:COMPUTERNAME", "User     : $env:USERDOMAIN\$env:USERNAME", "Date     : $($name.Substring(4))", [Environment]::OSVersion.VersionString)
    [IO.File]::WriteAllText((Join-Path $dest 'info.txt'), ($info -join "`r`n") + "`r`n", $utf8)
    return $dest
}

$result = @{ Ok = $false; Message = ''; Backup = '' }
try {
    $sig = Get-AuthenticodeSignature -LiteralPath $job.Lgpo
    if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch '(^|, )O=Microsoft Corporation(,|$)') { throw (T 'LGPO.exe has no valid Microsoft signature.') }

    if ($job.Action -eq 'backup') {
        $result.Backup = Backup-Policy -Description $job.Description
        $result.Message = (T 'Backup saved.')
    }
    else {
        if (-not (Test-Path -LiteralPath $job.GpoFolder -PathType Container)) { throw (T 'Backup not found: {0}' $($job.GpoFolder)) }
        # Always keep a way back. If this backup fails, nothing is changed.
        $result.Backup = Backup-Policy -Description (((T 'Before restoring') + " ") + $job.Description)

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
            Write-Host (T 'Restoring {0}' $($job.GpoFolder)) -ForegroundColor Yellow
            $code = Invoke-Lgpo -LgpoArgs @('/g', $job.GpoFolder) -Log (Join-Path $result.Backup 'lgpo_restore.log')
            if ($code -ne 0) { throw (T 'LGPO restore failed with exit code {0}.' $code) }
        }
        catch {
            foreach ($m in $moved) { Copy-Item -LiteralPath $m[1] -Destination $m[0] -Force }
            throw
        }
        Write-Host (T 'Refreshing policy') -ForegroundColor Yellow
        $ErrorActionPreference = 'Continue'
        $global:LASTEXITCODE = 0
        & "$env:SystemRoot\System32\gpupdate.exe" /force | Out-Host
        $result.Message = if ($LASTEXITCODE -eq 0) { (T 'Policy restored.') } else { (T 'Policy restored, but gpupdate ended with code {0}.' $LASTEXITCODE) }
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
        if (-not $exe) { throw (T 'LGPO.exe is not in the downloaded file.') }
        if (-not (Test-Signed $exe.FullName)) { throw (T 'The downloaded LGPO.exe has no valid Microsoft signature.') }
        $dir = Split-Path -Parent $Job.Target
        if (-not (Test-Path -LiteralPath $dir)) { $null = New-Item -ItemType Directory -Path $dir -Force }
        Copy-Item -LiteralPath $exe.FullName -Destination $Job.Target -Force
    }
    finally { Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue }
    return 'download'
}
