<#
.SYNOPSIS
Windows Software Batch Installer v2.3.0 - single-file edition for irm | iex.

.DESCRIPTION
Pick apps in a GUI and install them with winget, pip, Chocolatey or Scoop. Everything is in
this one file, including the app catalog, so it can run straight from a URL.
It can also free space taken by dev tools (package caches, project folders, Docker, WSL) and
back up or restore Local Group Policy.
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
