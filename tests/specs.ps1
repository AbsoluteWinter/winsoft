<#
.SYNOPSIS
Test the specs of the This PC page with made-up hardware. Changes nothing.

.DESCRIPTION
Run it on Windows:  powershell -NoProfile -ExecutionPolicy Bypass -File tests\specs.ps1
Add -Real to print the specs of this PC instead.
#>
param([string]$RepoRoot = $(if ($env:WINSOFT_REPO) { $env:WINSOFT_REPO } else { Split-Path -Parent $PSScriptRoot }), [switch]$Real)
$ErrorActionPreference = 'Stop'
foreach ($m in '10-Common', '11-Text', '48-PcSpecs') { . ([scriptblock]::Create([IO.File]::ReadAllText((Join-Path $RepoRoot "src\modules\$m.ps1")))) }
if ($Real) { ConvertTo-SpecText -Sections (& $SpecScanScript @{}).Sections -IncludePrivate; return }

$script:failures = 0
function Assert { param([bool]$Condition, [string]$What) if ($Condition) { "ok    $What" } else { $script:failures++; "FAIL  $What" } }

# Stands in for the real cmdlet: functions win over cmdlets
$fake = @{
    Win32_ComputerSystem = @{ Manufacturer = 'Example Corp'; Model = 'To Be Filled By O.E.M.'; PCSystemType = 1; PartOfDomain = $false; Domain = 'WORKGROUP'; HypervisorPresent = $true }
    Win32_BaseBoard = @{ Manufacturer = 'Example Corp'; Product = 'EX-B650' }
    Win32_BIOS = @{ SMBIOSBIOSVersion = '1.20'; ReleaseDate = [datetime]'2026-05-04'; SerialNumber = 'SN-SECRET-1' }
    Win32_OperatingSystem = @{ Caption = 'Microsoft Windows 11 Pro'; BuildNumber = '26200'; OSArchitecture = '64-bit'; InstallDate = [datetime]'2026-01-02'; LastBootUpTime = (Get-Date).AddHours(-50); TotalVisibleMemorySize = 65000000; FreePhysicalMemory = 32500000 }
    Win32_PnPEntity = @{ Name = 'Trusted Platform Module 2.0' }
    Win32_Processor = @{ Name = 'Example(R) Core(TM) 9   8945'; NumberOfCores = 8; NumberOfLogicalProcessors = 16; MaxClockSpeed = 4000; L3CacheSize = 16384; VirtualizationFirmwareEnabled = $false }
    Win32_PhysicalMemory = @(@{ Capacity = 32GB; SMBIOSMemoryType = 34; ConfiguredClockSpeed = 5600; Speed = 5600; Manufacturer = 'Example'; PartNumber = 'EX32G56  ' }, @{ Capacity = 32GB; SMBIOSMemoryType = 34; ConfiguredClockSpeed = 5600; Speed = 5600; Manufacturer = 'Unknown'; PartNumber = 'EX32G56' })
    Win32_PhysicalMemoryArray = @{ Use = 3; MemoryDevices = 2 }
    Win32_VideoController = @{ Name = 'Example Graphics 780'; AdapterRAM = 536870912; DriverVersion = '32.0.1'; DriverDate = [datetime]'2026-10-10'; CurrentHorizontalResolution = 2560; CurrentVerticalResolution = 1440; CurrentRefreshRate = 144 }
    MSFT_PhysicalDisk = @{ DeviceId = '0'; FriendlyName = 'Example SSD 1TB'; Size = 1000204886016; BusType = 17; MediaType = 4; HealthStatus = 0 }
    Win32_DiskDrive = @{ Index = 0; Model = 'Fallback disk'; Size = 1000204886016 }
}
$script:broken = @()
function Get-CimInstance {
    param([string]$ClassName, [string]$Namespace, [string]$Filter, [int]$OperationTimeoutSec)
    if ($script:broken -contains $ClassName) { throw "Access denied" }
    if ($fake.ContainsKey($ClassName)) { foreach ($f in $fake[$ClassName]) { [PSCustomObject]$f } }
}
function Get-Value { param($Scan, [string]$Title, [string]$Label) foreach ($s in $Scan.Sections) { if ($s.Title -eq $Title) { foreach ($r in $s.Rows) { if ($r.Label -eq $Label) { return $r.Value } } } } }

$scan = & $SpecScanScript @{}
Assert ((Get-Value $scan 'Computer' 'Model') -eq 'Example Corp') 'template text from the maker is left out'
Assert ((Get-Value $scan 'Computer' 'BIOS') -eq '1.20 (2026-05-04)') 'BIOS version and date'
Assert ((Get-Value $scan 'Windows' 'Edition') -eq 'Windows 11 Pro') 'Windows edition'
Assert ((Get-Value $scan 'Windows' 'Running for') -like '2 d 2 h*') 'time since the last start'
Assert ((Get-Value $scan 'Processor' 'Name') -eq 'Example Core 9 8945') 'processor name is tidied'
Assert ((Get-Value $scan 'Processor' 'Base speed') -eq '4.0 GHz') 'processor speed'
Assert ((Get-Value $scan 'Processor' 'L3 cache') -eq '16 MB') 'L3 cache'
Assert ((Get-Value $scan 'Processor' 'Virtualization') -eq 'On') 'virtualization is on when a hypervisor runs'
Assert ((Get-Value $scan 'Memory' 'Total') -like '64 GB (62 GB usable)') "installed memory ($(Get-Value $scan 'Memory' 'Total'))"
Assert ((Get-Value $scan 'Memory' 'Slots') -eq '2 of 2 used') 'memory slots'
Assert ((Get-Value $scan 'Memory' 'Module 1') -eq '32 GB DDR5 5600 MT/s Example EX32G56') 'memory module'
Assert ((Get-Value $scan 'Memory' 'Module 2') -eq '32 GB DDR5 5600 MT/s EX32G56') 'unknown maker is left out'
Assert ((Get-Value $scan 'Graphics' 'Display') -eq '2560 x 1440, 144 Hz') 'display mode'
Assert ((Get-Value $scan 'Storage' 'Disk 0') -eq "Example SSD 1TB`n931.5 GB, NVMe, SSD, healthy") "disk ($(Get-Value $scan 'Storage' 'Disk 0'))"
Assert (@($scan.Sections | Where-Object { $_.Title -like 'Network*' }).Count -gt 0) 'there is a network section'

$public = ConvertTo-SpecText -Sections $scan.Sections
$full = ConvertTo-SpecText -Sections $scan.Sections -IncludePrivate
Assert ($public -notmatch 'SN-SECRET-1|IPv4|MAC address|Gateway|DNS') 'the normal copy has no serial number or addresses'
Assert ($full -match 'SN-SECRET-1') 'the full copy has the serial number'
Assert ($public -match 'Disk 0: Example SSD 1TB, 931.5 GB') 'values of two lines are copied as one'

$script:broken = 'Win32_Processor', 'MSFT_PhysicalDisk'
$scan = & $SpecScanScript @{}
Assert ((Get-Value $scan 'Processor' 'Not complete') -like '*Access denied*') 'a part that fails says so'
Assert ((Get-Value $scan 'Memory' 'Slots') -eq '2 of 2 used') 'the other parts still work'
Assert ((Get-Value $scan 'Storage' 'Disk 0') -like 'Fallback disk*') 'disks fall back to the older source'
if ($script:failures) { "$($script:failures) test(s) failed" } else { 'All tests passed' }
$global:LASTEXITCODE = $script:failures
