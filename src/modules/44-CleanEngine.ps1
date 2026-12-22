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
