param(
    [string]$CatalogPath,
    [switch]$ValidateCatalog
)

# This script block itself, to open the window again after a language change (80-Start.ps1)
$SelfBlock = $MyInvocation.MyCommand.ScriptBlock

# Options for irm | iex, which cannot pass arguments
if ([string]::IsNullOrWhiteSpace($CatalogPath) -and $env:BATCHINSTALLER_CATALOG) { $CatalogPath = $env:BATCHINSTALLER_CATALOG }
if (-not $ValidateCatalog -and $env:BATCHINSTALLER_VALIDATE -eq '1') { $ValidateCatalog = [switch]$true }

if ($env:OS -ne 'Windows_NT') { Write-Host "This installer only runs on Windows." -ForegroundColor Red; return }
if ($PSVersionTable.PSVersion.Major -lt 5) { Write-Host "This installer needs Windows PowerShell 5.1 or later." -ForegroundColor Red; return }
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch {}

