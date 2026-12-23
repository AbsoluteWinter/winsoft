# ==============================================================================
# Common.ps1 - metadata, safety helpers and catalog loading
# No WPF code here, so tests can dot-source this file on any machine.
# ==============================================================================

$ScriptName        = "Windows Software Batch Installer"
$ScriptVersion     = "2.5.0"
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
    if ($schema -ne 1) { $problems.Add((T 'schema_version is {0}, expected 1. Loading anyway.' $schema)) }

    $index = 0
    foreach ($a in @($doc.apps)) {
        $index++
        $id = [string](Get-JsonValue $a 'id' '')
        if (-not (Test-PackageIdSafe $id)) {
            $problems.Add((T 'apps[{0}]: id "{1}" is missing or has characters that are not allowed. Skipped.' $index $id))
            continue
        }
        $key = $id.ToLowerInvariant()
        if ($seen.ContainsKey($key)) {
            $problems.Add((T 'apps[{0}]: duplicate id "{1}". Skipped.' $index $id))
            continue
        }
        $manager = ([string](Get-JsonValue $a 'manager' 'winget')).ToLowerInvariant()
        if (@('winget', 'pip', 'choco', 'chocolatey', 'scoop') -notcontains $manager) {
            $problems.Add((T 'apps[{0}]: "{1}" has unknown manager "{2}". Skipped.' $index $id $manager))
            continue
        }
        $pin = [string](Get-JsonValue $a 'version' '')
        if ($pin -and -not (Test-PackageIdSafe $pin)) {
            $problems.Add((T 'apps[{0}]: "{1}" has an invalid pinned version "{2}". Using latest instead.' $index $id $pin))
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
        if ([string]::IsNullOrWhiteSpace($pkey)) { $problems.Add((T 'A preset has no key. Skipped.')); continue }
        $ids = New-Object System.Collections.Generic.List[string]
        foreach ($pid2 in @(Get-JsonValue $p 'ids' @())) {
            if ($seen.ContainsKey(([string]$pid2).ToLowerInvariant())) { $ids.Add([string]$pid2) }
            else { $problems.Add((T 'Preset "{0}" lists "{1}", which is not in apps. Ignored.' $pkey $pid2)) }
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

