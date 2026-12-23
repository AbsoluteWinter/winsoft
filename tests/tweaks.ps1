<#
.SYNOPSIS
Test the Utilities page in a temporary registry key (HKCU\Software\WinsoftTest-...).

.DESCRIPTION
Run it on Windows:  powershell -NoProfile -ExecutionPolicy Bypass -File tests\tweaks.ps1
The real settings are not changed.
#>
param([string]$RepoRoot = $(if ($env:WINSOFT_REPO) { $env:WINSOFT_REPO } else { Split-Path -Parent $PSScriptRoot }))
$ErrorActionPreference = 'Stop'
$testKey = 'WinsoftTest-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
$TweakTestRoot = "Software\$testKey"
foreach ($m in '10-Common', '11-Text', '49-Tweaks') { . ([scriptblock]::Create([IO.File]::ReadAllText((Join-Path $RepoRoot "src\modules\$m.ps1")))) }
. $TweakLibrary
$IsWindows11 = $true
$script:failures = 0
function Assert { param([bool]$Condition, [string]$What) if ($Condition) { "ok    $What" } else { $script:failures++; "FAIL  $What" } }
function Get-Tweak { param([string]$Id) $Tweaks | Where-Object { $_.Id -eq $Id } }

try {
    Assert (@($Tweaks | ForEach-Object { $_.Id } | Select-Object -Unique).Count -eq $Tweaks.Count) 'every tweak has its own Id'
    foreach ($t in $Tweaks) {
        $start = Get-TweakState $t
        $on = @(Invoke-TweakChanges -Changes @([PSCustomObject]@{ Id = $t.Id; On = $true }))
        $isOn = Get-TweakState $t
        $off = @(Invoke-TweakChanges -Changes @([PSCustomObject]@{ Id = $t.Id; On = $false }))
        $isOff = Get-TweakState $t
        Assert ($start -eq 'off' -and $isOn -eq 'on' -and $isOff -eq 'off' -and $on.Count -eq 0 -and $off.Count -eq 0) "$($t.Id): off, on, off again ($start, $isOn, $isOff) $on $off"
    }
    # Turning off twice must be harmless
    Assert (@(Invoke-TweakChanges -Changes @($Tweaks | ForEach-Object { [PSCustomObject]@{ Id = $_.Id; On = $false } })).Count -eq 0) 'turning everything off twice is harmless'
    Assert (@(Invoke-TweakChanges -Changes @([PSCustomObject]@{ Id = 'nope'; On = $true })).Count -eq 0) 'an unknown Id is ignored'

    # What belongs to others stays
    Set-TweakValue CU "$BackgroundKey\OtherApp" '' 'Other'
    Set-TweakValue CU $Ps1ShellKey '' 'Edit'
    Invoke-TweakChanges -Changes @($Tweaks | ForEach-Object { [PSCustomObject]@{ Id = $_.Id; On = $true } })
    Invoke-TweakChanges -Changes @($Tweaks | ForEach-Object { [PSCustomObject]@{ Id = $_.Id; On = $false } })
    Assert ((Get-TweakValue CU "$BackgroundKey\OtherApp" '') -eq 'Other') 'menu entries of other apps stay'
    Assert ((Get-TweakValue CU $Ps1ShellKey '') -eq 'Edit') 'an earlier double-click action comes back'

    # States that cannot be changed
    Set-TweakValue LM 'Software\Classes\.txt\ShellNew' 'NullFile' ''
    Assert ((Get-TweakState (Get-Tweak 'new-txt')) -like 'Windows already*') 'an entry that Windows has is not offered'
    Set-TweakValue CU 'Software\Microsoft\Windows\CurrentVersion\Explorer\FileExts\.ps1\UserChoice' 'ProgId' 'Other.ps1'
    Assert ((Get-TweakState (Get-Tweak 'run-ps1')) -like 'You chose*') 'a default app for .ps1 files is respected'

    # The elevated worker: only admin tweaks, only by Id
    $job = Join-Path ([IO.Path]::GetTempPath()) "$testKey.json"; $result = "$job.result"
    ConvertTo-Json -Depth 4 -InputObject @{ Changes = @(@{ Id = 'long-paths'; On = $true }, @{ Id = 'hidden-files'; On = $true }); ResultPath = $result } | Set-Content -LiteralPath $job -Encoding UTF8
    & ([scriptblock]::Create($TweakWorkerCode)) -JobPath $job
    Assert (@((Get-Content -LiteralPath $result -Raw | ConvertFrom-Json).Problems).Count -eq 0) 'the worker reports no problem'
    Assert ((Get-TweakState (Get-Tweak 'long-paths')) -eq 'on') 'the worker changes an admin tweak'
    Assert ((Get-TweakState (Get-Tweak 'hidden-files')) -eq 'off') 'the worker leaves other tweaks alone'
    Remove-Item -LiteralPath $job, $result -Force
}
finally { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree("Software\$testKey", $false) }
if ($script:failures) { "$($script:failures) test(s) failed" } else { 'All tests passed' }
$global:LASTEXITCODE = $script:failures
