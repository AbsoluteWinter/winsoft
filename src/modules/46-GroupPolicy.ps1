# ==============================================================================
# GroupPolicy.ps1 - back up and restore Local Group Policy with Microsoft's LGPO.exe
# Backups use the same layout as LGPO-Tool.bat: GPO_yyyyMMdd_HHmmss\{GUID}\ plus info.txt,
# so the two tools can read each other's folders.
# ==============================================================================

$LgpoDownloadUrl  = 'https://download.microsoft.com/download/8/5/C/85C25433-A1B0-4FFA-9429-7E023E7DA8D8/LGPO.zip'
$LgpoDownloadPage = 'https://www.microsoft.com/en-us/download/details.aspx?id=55319'
$LgpoDefaultPath  = Join-Path $env:LOCALAPPDATA 'Winsoft\LGPO\LGPO.exe'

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

$LgpoDownloadScript = {
    # $Job: Url, Target. Returns nothing; throws when the download or the signature is wrong.
    param([hashtable]$Job)
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    $temp = Join-Path $env:TEMP ('winsoft_lgpo_' + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $temp
    try {
        $zip = Join-Path $temp 'LGPO.zip'
        Invoke-WebRequest -Uri $Job.Url -OutFile $zip -UseBasicParsing
        Expand-Archive -LiteralPath $zip -DestinationPath $temp -Force
        $exe = Get-ChildItem -LiteralPath $temp -Recurse -Filter 'LGPO.exe' | Select-Object -First 1
        if (-not $exe) { throw 'LGPO.exe is not in the downloaded file.' }
        $sig = Get-AuthenticodeSignature -LiteralPath $exe.FullName
        if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch '(^|, )O=Microsoft Corporation(,|$)') { throw 'The downloaded LGPO.exe has no valid Microsoft signature.' }
        $dir = Split-Path -Parent $Job.Target
        if (-not (Test-Path -LiteralPath $dir)) { $null = New-Item -ItemType Directory -Path $dir -Force }
        Copy-Item -LiteralPath $exe.FullName -Destination $Job.Target -Force
    }
    finally { Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue }
}
