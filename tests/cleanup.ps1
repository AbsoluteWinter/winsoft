<#
.SYNOPSIS
Test the cleanup scan and the cleanup itself on made-up folders in TEMP.

.DESCRIPTION
Run it on Windows:  powershell -NoProfile -ExecutionPolicy Bypass -File tests\cleanup.ps1
All environment variables that point at real caches are moved into the test folder first, so
nothing outside it is touched. Docker, pnpm and WSL are not tested.
#>
param([string]$RepoRoot = $(if ($env:WINSOFT_REPO) { $env:WINSOFT_REPO } else { Split-Path -Parent $PSScriptRoot }))
$ErrorActionPreference = 'Stop'
foreach ($m in '10-Common', '11-Text', '12-Settings', '42-CleanTypes', '43-CleanRules', '44-CleanEngine', '46-GroupPolicy') {
    . ([scriptblock]::Create([IO.File]::ReadAllText((Join-Path $RepoRoot "src\modules\$m.ps1"))))
}

$script:failures = 0
function Assert {
    param([bool]$Condition, [string]$What)
    if ($Condition) { "ok    $What" } else { $script:failures++; "FAIL  $What" }
}
function New-Data {
    # A file big enough to pass the 1 MB limit
    param([string]$Path, [int]$Bytes = 1200000)
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    [IO.File]::WriteAllBytes($Path, (New-Object byte[] $Bytes))
}
function New-Text { param([string]$Path, [string]$Text = 'x') $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path)); [IO.File]::WriteAllText($Path, $Text) }

$root = Join-Path ([IO.Path]::GetTempPath().TrimEnd('\')) ('winsoft-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$null = [IO.Directory]::CreateDirectory($root)
$saved = @{}
$redirect = @{ USERPROFILE = "$root\home"; APPDATA = "$root\home\AppData\Roaming"; LOCALAPPDATA = "$root\home\AppData\Local"; TEMP = "$root\temp"
               UV_CACHE_DIR = ''; PIP_CACHE_DIR = ''; npm_config_cache = ''; CARGO_HOME = ''; GOPATH = ''; HF_HOME = ''; NUGET_PACKAGES = "$root\not-a-cache" }
foreach ($r in $CleanRules) { if ($r.Env -and -not $redirect.ContainsKey($r.Env)) { $redirect[$r.Env] = '' } }
foreach ($k in $redirect.Keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k); [Environment]::SetEnvironmentVariable($k, $redirect[$k]) }
$oldPath = $env:PATH

try {
    $local = $redirect.LOCALAPPDATA; $userHome = $redirect.USERPROFILE; $code = "$root\code"
    # Caches
    New-Data "$local\uv\cache\wheels-v5\a.whl"; New-Text "$local\uv\cache\CACHEDIR.TAG"
    New-Data "$local\pip\cache\http-v2\a"; New-Text "$local\pip\cache\keep-me.txt"
    New-Data "$local\npm-cache\_cacache\a"; New-Data "$local\npm-cache\_npx\1\a"
    New-Data "$userHome\.cache\huggingface\hub\models--org--model\blobs\a"; New-Text "$userHome\.cache\huggingface\token" 'secret'
    New-Data "$local\JetBrains\PyCharm2026.1\caches\a"; New-Text "$local\JetBrains\PyCharm2026.1\LocalHistory\a"
    New-Data "$userHome\go\pkg\mod\x@v1\a.go"; [IO.File]::SetAttributes("$userHome\go\pkg\mod\x@v1\a.go", 'ReadOnly')
    New-Data "$root\not-a-cache\thesis.docx"      # NUGET_PACKAGES points at something else
    # Projects
    New-Text "$code\web\package.json"; New-Data "$code\web\node_modules\a\index.js"; New-Data "$code\web\.next\a"; New-Data "$code\web\dist\a.js"
    New-Data "$code\not-node\node_modules\a"      # no package.json next to it
    New-Text "$code\py\pyproject.toml"; New-Text "$code\py\.venv\pyvenv.cfg"; New-Data "$code\py\.venv\Lib\a"
    New-Data "$code\py\pkg\__pycache__\a.pyc" 700000; New-Data "$code\py\__pycache__\b.pyc" 700000; New-Text "$code\py\main.py"
    New-Text "$code\old\Cargo.toml"; New-Data "$code\old\target\debug\a"
    New-Text "$code\noreq\venv\pyvenv.cfg"; New-Data "$code\noreq\venv\Lib\a"
    foreach ($f in [IO.Directory]::GetFiles("$code\old", '*', 'AllDirectories')) { [IO.File]::SetLastWriteTime($f, (Get-Date).AddDays(-200)) }
    # A path far over 260 characters
    $deep = "$code\web\node_modules" + ('\' + ('d' * 60)) * 6
    $null = [IO.Directory]::CreateDirectory($(if ($PSVersionTable.PSVersion.Major -ge 6) { $deep } else { '\\?\' + $deep }))
    # A junction inside node_modules that points at files that must survive
    New-Data "$root\precious\file.bin"
    $junction = $true
    try { $null = New-Item -ItemType Junction -Path "$code\web\node_modules\linked" -Target "$root\precious" } catch { $junction = $false; "skip  junction test: $($_.Exception.Message)" }

    $git = Get-Command git.exe -ErrorAction SilentlyContinue
    if ($git) {
        New-Text "$code\repo\pyproject.toml"; New-Data "$code\repo\build\tracked.ps1"; New-Data "$code\repo\dist\made.whl"; New-Data "$code\repo\out\unsure.bin"
        New-Text "$code\repo\.gitignore" "dist/`n"
        & git -C "$code\repo" init -q; & git -C "$code\repo" -c core.autocrlf=false add build pyproject.toml .gitignore
    } else { 'skip  Git tests: git.exe not found' }

    function Invoke-Scan {
        $job = @{ TypeCode = $CleanTypeCode; Progress = $null; Rules = $CleanRules; ProjectFolders = [string[]]@($code, "$code\web"); MinAgeDays = 30 }
        & $CleanScanScript $job
    }
    $scan = Invoke-Scan
    foreach ($n in $scan.Notes) { "note  $n" }
    $by = @{}; foreach ($i in $scan.Items) { $by[$i.Name] = $i }

    Assert ($by.ContainsKey('uv cache') -and $by['uv cache'].Suggested) 'uv cache is found and suggested'
    Assert ($by.ContainsKey('npx packages') -and -not $by['npx packages'].Suggested) 'npx packages are found, not suggested'
    Assert ($by.ContainsKey('Hugging Face: org/model')) 'Hugging Face models get a row each'
    Assert (-not $by.ContainsKey('NuGet packages')) 'a variable that points at a normal folder is ignored'
    Assert ($by.ContainsKey('web: node_modules') -and $by['web: node_modules'].Level -eq 'Reinstall') 'node_modules is found'
    Assert (@($scan.Items | Where-Object { $_.Name -eq 'web: node_modules' }).Count -eq 1) 'a nested project folder is not counted twice'
    Assert ($by['web: node_modules'].Size -lt 2000000) 'the target of a junction is not counted'
    Assert (-not $by.ContainsKey('web: Build output')) 'dist outside Git is left alone'
    Assert (@($scan.Items | Where-Object { $_.Detail -like '*not-node*' }).Count -eq 0) 'node_modules without package.json is left alone'
    Assert ($by.ContainsKey('py: Python caches') -and $by['py: Python caches'].Paths.Count -eq 2) '__pycache__ folders of a project are one row'
    Assert (-not $by['py: Python caches'].Suggested) 'a project changed today is not suggested'
    Assert ($by['old: Rust build (target)'].Suggested) 'an old project is suggested'
    Assert ($by['noreq: Python environment'].Level -eq 'Check first') 'a venv without requirements needs a check'
    if ($git) {
        $out = $by['repo: Build output']
        Assert ($out -and $out.Paths.Count -eq 1 -and $out.Paths[0] -like '*\repo\dist') 'only the ignored output folder of a repo is offered'
    }

    # Safety check
    $keep = [string[]]@($userHome, $redirect.APPDATA, $local, $code)
    $sys = [string[]]@($env:SystemRoot)
    Assert ($null -ne [WinsoftClean2.Disk]::WhyUnsafe('C:\', $keep, $sys)) 'a drive root is refused'
    Assert ($null -ne [WinsoftClean2.Disk]::WhyUnsafe($userHome, $keep, $sys)) 'the user profile is refused'
    Assert ($null -ne [WinsoftClean2.Disk]::WhyUnsafe($root, $keep, $sys)) 'a parent of the user profile is refused'
    Assert ($null -ne [WinsoftClean2.Disk]::WhyUnsafe("$env:SystemRoot\System32", $keep, $sys)) 'the Windows folder is refused'
    Assert ($null -ne [WinsoftClean2.Disk]::WhyUnsafe('\\server\share\x', $keep, $sys)) 'a network folder is refused'
    Assert ($null -eq [WinsoftClean2.Disk]::WhyUnsafe("$local\uv\cache", $keep, $sys)) 'a cache is accepted'
    if ($junction) {
        $null = New-Item -ItemType Junction -Path "$root\temp-link" -Target $userHome
        Assert ($null -ne [WinsoftClean2.Disk]::WhyUnsafe("$root\temp-link", $keep, $sys)) 'a junction to the user profile is refused'
    }

    # Clean for good, with a file held open in one project
    $lock = [IO.File]::Open("$code\old\target\debug\a", 'Open', 'Read', 'None')
    $job = @{ Progress = New-Object WinsoftClean2.CleanProgress; Items = @($scan.Items | Where-Object { $_.Action -in 'contents', 'folder' }); DeleteMode = 'permanent'; Hwnd = [IntPtr]::Zero; Keep = $keep; System = $sys; CompactWorker = '' }
    $run = & $CleanRunScript $job
    $lock.Dispose()
    foreach ($l in $run.Report) { if (-not $l.Ok) { "note  $($l.Item.Name): $($l.Text)" } }
    $locked = $run.Report | Where-Object { $_.Item.Name -eq 'old: Rust build (target)' }
    Assert (-not $locked.Ok) 'a folder in use is reported'
    Assert ([IO.File]::Exists("$code\old\target\debug\a")) 'a folder in use is left whole'
    Assert (@($run.Report | Where-Object { -not $_.Ok }).Count -eq 1) 'everything else was cleaned'
    Assert ([IO.Directory]::Exists("$local\uv\cache") -and [IO.Directory]::GetFileSystemEntries("$local\uv\cache").Count -eq 0) 'a cache folder is emptied but kept'
    Assert ([IO.File]::Exists("$local\pip\cache\keep-me.txt")) 'files next to the pip cache are kept'
    Assert ([IO.File]::Exists("$userHome\.cache\huggingface\token")) 'the Hugging Face token is kept'
    Assert ([IO.File]::Exists("$local\JetBrains\PyCharm2026.1\LocalHistory\a")) 'JetBrains Local History is kept'
    Assert ([IO.Directory]::GetFileSystemEntries("$userHome\go\pkg\mod").Count -eq 0) 'read-only Go modules are removed'
    Assert (-not [IO.Directory]::Exists("$code\web\node_modules")) 'node_modules with very long paths is removed'
    Assert ([IO.File]::Exists("$root\precious\file.bin")) 'files behind a junction survive'
    Assert ([IO.File]::Exists("$code\web\package.json") -and [IO.File]::Exists("$code\py\main.py")) 'source files are kept'
    Assert ([IO.File]::Exists("$root\not-a-cache\thesis.docx")) 'unrelated files are kept'
    if ($git) { Assert ([IO.File]::Exists("$code\repo\build\tracked.ps1") -and [IO.File]::Exists("$code\repo\out\unsure.bin")) 'tracked and not ignored folders are kept' }
    Assert (@([IO.Directory]::GetDirectories($root, '.winsoft-del-*', 'AllDirectories')).Count -eq 0) 'no temporary folder is left behind'

    # Recycle Bin
    New-Data "$code\web\node_modules\b\index.js"
    $scan = Invoke-Scan
    $job.Items = @($scan.Items | Where-Object { $_.Name -eq 'web: node_modules' }); $job.DeleteMode = 'smart'
    $run = & $CleanRunScript $job
    Assert ($run.Report[0].Ok -and $run.Report[0].Text -eq 'In Recycle Bin' -and -not [IO.Directory]::Exists("$code\web\node_modules")) "a project folder goes to the Recycle Bin ($($run.Report[0].Text))"

    # Settings and policy list
    $file = "$root\settings.json"
    $s = Read-WinsoftSettings -Path $file
    Assert ($s.DeleteMode -eq 'smart' -and $null -eq $s.ProjectFolders) 'settings have defaults'
    $s.DeleteMode = 'permanent'; $s.ProjectFolders = [string[]]@($code)
    Save-WinsoftSettings -Settings $s -Path $file
    $s = Read-WinsoftSettings -Path $file
    Assert ($s.DeleteMode -eq 'permanent' -and $s.ProjectFolders.Count -eq 1 -and $s.ProjectFolders[0] -eq $code) 'settings survive a save'
    $s.ProjectFolders = [string[]]@(); Save-WinsoftSettings -Settings $s -Path $file; $s = Read-WinsoftSettings -Path $file
    Assert ($null -ne $s.ProjectFolders -and $s.ProjectFolders.Count -eq 0) 'an empty project list stays empty'
    New-Text $file '{ broken'
    Assert ((Read-WinsoftSettings -Path $file).DeleteMode -eq 'smart') 'a broken settings file gives the defaults'

    New-Text "$root\gpo\GPO_20261203_101530\{A}\DomainSysvol\GPO\Machine\registry.pol"
    New-Text "$root\gpo\GPO_20261203_101530\info.txt" "Baseline`r`nComputer : PC01`r`n"
    $null = [IO.Directory]::CreateDirectory("$root\gpo\GPO_20261204_101530")
    $backups = @(Get-PolicyBackups -Folder "$root\gpo")
    Assert ($backups.Count -eq 2 -and -not $backups[0].IsComplete -and $backups[1].Description -eq 'Baseline' -and $backups[1].Computer -eq 'PC01' -and $backups[1].Contents -eq 'Computer') 'policy backups are listed, incomplete ones marked'
    New-Text "$local\Microsoft\WinGet\Packages\${LgpoWingetId}_Microsoft.Winget.Source_x\LGPO_30\LGPO.exe"
    New-Text "$local\Microsoft\WinGet\Packages\Other.App_x\LGPO.exe"
    $foundLgpo = @(Find-WingetLgpo -PackageId $LgpoWingetId | Where-Object { $_ -like "$root*" })
    Assert ($foundLgpo.Count -eq 1 -and $foundLgpo[0] -like '*\LGPO_30\LGPO.exe') 'LGPO.exe installed by winget is found'
    # A stand-in for winget that does nothing: the setup must go on to the download
    New-Text "$root\fake-winget.cmd" '@exit /b 1'
    $setupError = ''
    try { $null = & $LgpoSetupScript @{ Winget = "$root\fake-winget.cmd"; PackageId = $LgpoWingetId; Finder = ${function:Find-WingetLgpo}.ToString(); Url = 'http://127.0.0.1:9/none.zip'; Target = "$root\lgpo\LGPO.exe" } } catch { $setupError = "$_" }
    Assert ($setupError -and -not [IO.File]::Exists("$root\lgpo\LGPO.exe")) 'an unsigned winget copy is not accepted, and a failed download says so'
    Assert (-not (Test-LgpoFile "$root\gpo\GPO_20261203_101530\info.txt")) 'an unsigned file is not accepted as LGPO.exe'
}
finally {
    foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) }
    $env:PATH = $oldPath
    # Handles read-only files, long paths and junctions
    if ('WinsoftClean2.Disk' -as [type]) { $null = [WinsoftClean2.Disk]::DeleteFolder($root) }
}
if ($script:failures) { "$($script:failures) test(s) failed" } else { 'All tests passed' }
$global:LASTEXITCODE = $script:failures
