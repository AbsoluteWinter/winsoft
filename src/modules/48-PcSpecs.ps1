# ==============================================================================
# PcSpecs.ps1 - read the specs of this PC (hardware, Windows, network)
# Only reads, needs no admin rights and sends nothing anywhere.
# ==============================================================================

$SpecScanScript = {
    # Runs in a background runspace, so it must be self-contained. Returns a list of sections:
    #   Title, Column (0 left, 1 right) and Rows: Label, Value, Percent (-1 = no bar), IsPrivate
    # IsPrivate marks what should not end up in a forum post: serial number, IP and MAC addresses.
    param([hashtable]$Job)
    $ErrorActionPreference = 'Stop'
    $sections = New-Object System.Collections.Generic.List[object]
    $script:rows = $null
    $inv = [Globalization.CultureInfo]::InvariantCulture

    function Add-Row {
        param([string]$Label, $Value, [double]$Percent = -1, [switch]$Private)
        $text = ([string]$Value).Trim()
        if (-not $text) { return }
        $script:rows.Add([PSCustomObject]@{ Label = (T $Label); Value = $text; Percent = $Percent; HasBar = ($Percent -ge 0); IsPrivate = [bool]$Private })
    }
    function Add-Section {
        # One part that cannot be read must not hide the others
        param([string]$Title, [int]$Column, [scriptblock]$Read)
        $script:rows = New-Object System.Collections.Generic.List[object]
        try { . $Read } catch { Add-Row 'Not complete' (T 'Windows did not give all details: {0}' $($_.Exception.Message)) }
        if ($script:rows.Count) { $sections.Add([PSCustomObject]@{ Title = (T $Title); Column = $Column; Rows = $script:rows.ToArray() }) }
    }
    function Get-Cim {
        param([string]$Class, [string]$Namespace = 'root/cimv2', [string]$Filter)
        $cimArgs = @{ ClassName = $Class; Namespace = $Namespace; OperationTimeoutSec = 20 }
        if ($Filter) { $cimArgs.Filter = $Filter }
        return @(Get-CimInstance @cimArgs)
    }
    function Get-RegValue {
        param([string]$Path, [string]$Name)
        $key = Get-ItemProperty -LiteralPath $Path -ErrorAction SilentlyContinue
        if ($key -and $key.PSObject.Properties[$Name]) { return $key.$Name }
    }
    function Format-Size {
        param([double]$Bytes)
        foreach ($u in @(@(1TB, 'TB', '0.##'), @(1GB, 'GB', '0.#'), @(1MB, 'MB', '0'))) {
            if ($Bytes -ge $u[0]) { return ($Bytes / $u[0]).ToString($u[2], $inv) + ' ' + $u[1] }
        }
        return ($Bytes / 1KB).ToString('0', $inv) + ' KB'
    }
    function Get-RealText {
        # Many boards ship with the maker's template text still in place
        param($Text)
        $t = ([string]$Text).Trim()
        if ($t -match '^(To Be Filled By O\.?E\.?M\.?|Default string|System (manufacturer|Product Name|Serial Number|Version)|Not Specified|Not Applicable|None|Unknown|O\.E\.M\.|INVALID|0+)$') { return '' }
        return $t
    }

    Add-Section 'Computer' 0 {
        $cs = Get-Cim Win32_ComputerSystem | Select-Object -First 1
        Add-Row 'Name' $env:COMPUTERNAME
        Add-Row 'Model' ((@((Get-RealText $cs.Manufacturer), (Get-RealText $cs.Model)) | Where-Object { $_ }) -join ' ')
        $kind = @{ 1 = (T 'Desktop'); 2 = (T 'Laptop or tablet'); 3 = (T 'Workstation'); 4 = (T 'Server'); 5 = (T 'Small office server'); 7 = (T 'Server') }[[int]$cs.PCSystemType]
        Add-Row 'Type' $kind
        Add-Row $(if ($cs.PartOfDomain) { (T 'Domain') } else { (T 'Workgroup') }) $cs.Domain
        $board = Get-Cim Win32_BaseBoard | Select-Object -First 1
        Add-Row 'Motherboard' ((@((Get-RealText $board.Manufacturer), (Get-RealText $board.Product)) | Where-Object { $_ }) -join ' ')
        $bios = Get-Cim Win32_BIOS | Select-Object -First 1
        $biosDate = if ($bios.ReleaseDate) { ' (' + ([datetime]$bios.ReleaseDate).ToString('yyyy-MM-dd') + ')' } else { '' }
        Add-Row 'BIOS' "$($bios.SMBIOSBIOSVersion)$biosDate"
        Add-Row 'Serial number' (Get-RealText $bios.SerialNumber) -Private
        foreach ($b in (Get-Cim Win32_Battery)) { Add-Row 'Battery' (T '{0}% charged' $($b.EstimatedChargeRemaining)) ([Math]::Min(100, [double]$b.EstimatedChargeRemaining)) }
    }

    Add-Section 'Windows' 0 {
        $os = Get-Cim Win32_OperatingSystem | Select-Object -First 1
        $cv = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
        Add-Row 'Edition' ($os.Caption -replace '^Microsoft\s+', '')
        Add-Row 'Version' (Get-RegValue $cv 'DisplayVersion')
        $ubr = Get-RegValue $cv 'UBR'
        Add-Row 'Build' $(if ($null -ne $ubr) { "$($os.BuildNumber).$ubr" } else { $os.BuildNumber })
        Add-Row 'Architecture' $os.OSArchitecture
        if ($os.InstallDate) { Add-Row 'Installed on' ([datetime]$os.InstallDate).ToString('yyyy-MM-dd') }
        if ($os.LastBootUpTime) {
            $up = (Get-Date) - [datetime]$os.LastBootUpTime
            $upText = if ($up.TotalDays -ge 1) { (T '{0} d {1} h' $([int][Math]::Floor($up.TotalDays)) $($up.Hours)) } else { (T '{0} h {1} min' $($up.Hours) $($up.Minutes)) }
            Add-Row 'Running for' (T '{0} (since {1})' $upText $(([datetime]$os.LastBootUpTime).ToString('yyyy-MM-dd HH:mm')))
        }
        $secureBoot = Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\State' 'UEFISecureBootEnabled'
        Add-Row 'Secure Boot' $(if ($secureBoot -eq 1) { (T 'On') } elseif ($null -ne $secureBoot) { (T 'Off') } else { (T 'Not supported (legacy BIOS mode)') })
        # Win32_Tpm needs admin rights; the device list does not
        $tpm = Get-Cim Win32_PnPEntity -Filter "PNPClass = 'SecurityDevices'" | Where-Object { $_.Name -match 'Trusted Platform Module|TPM' } | Select-Object -First 1
        Add-Row 'TPM' $(if ($tpm) { $tpm.Name } else { (T 'Not found') })
    }

    Add-Section 'Processor' 0 {
        $cpus = Get-Cim Win32_Processor
        $hypervisor = [bool](Get-Cim Win32_ComputerSystem | Select-Object -First 1).HypervisorPresent
        foreach ($cpu in $cpus) {
            Add-Row 'Name' (($cpu.Name -replace '\((R|TM)\)', '') -replace '\s+', ' ')
            Add-Row 'Cores' (T '{0} cores, {1} threads' $($cpu.NumberOfCores) $($cpu.NumberOfLogicalProcessors))
            if ($cpu.MaxClockSpeed) { Add-Row 'Base speed' (([double]$cpu.MaxClockSpeed / 1000).ToString('0.0#', $inv) + ' GHz') }
            if ($cpu.L3CacheSize) { Add-Row 'L3 cache' (Format-Size ([double]$cpu.L3CacheSize * 1KB)) }
        }
        # With Hyper-V or WSL running, Windows reports the firmware flag as off
        Add-Row 'Virtualization' $(if ($hypervisor -or $cpus[0].VirtualizationFirmwareEnabled) { (T 'On') } else { (T 'Off') })
    }

    Add-Section 'Memory' 0 {
        $os = Get-Cim Win32_OperatingSystem | Select-Object -First 1
        $sticks = @(Get-Cim Win32_PhysicalMemory)
        $total = [double]$os.TotalVisibleMemorySize * 1KB
        $free = [double]$os.FreePhysicalMemory * 1KB
        $installed = [double]0
        foreach ($s in $sticks) { $installed += [double]$s.Capacity }
        if ($installed -gt 0) { Add-Row 'Total' (T '{0} ({1} usable)' $(Format-Size $installed) $(Format-Size $total)) } else { Add-Row 'Usable' (Format-Size $total) }
        if ($total -gt 0) { Add-Row 'In use' (T '{0} of {1}' $(Format-Size ($total - $free)) $(Format-Size $total)) (100 * ($total - $free) / $total) }
        $types = @{ 20 = 'DDR'; 21 = 'DDR2'; 24 = 'DDR3'; 26 = 'DDR4'; 27 = 'LPDDR'; 28 = 'LPDDR2'; 29 = 'LPDDR3'; 30 = 'LPDDR4'; 34 = 'DDR5'; 35 = 'LPDDR5' }
        $slots = 0
        foreach ($a in (Get-Cim Win32_PhysicalMemoryArray)) { if ($a.Use -eq 3) { $slots += [int]$a.MemoryDevices } }
        if ($slots -ge $sticks.Count -and $sticks.Count -gt 0) { Add-Row 'Slots' (T '{0} of {1} used' $($sticks.Count) $slots) }
        $n = 0
        foreach ($s in $sticks) {
            $n++
            $speed = if ($s.ConfiguredClockSpeed) { $s.ConfiguredClockSpeed } else { $s.Speed }
            $parts = @((Format-Size ([double]$s.Capacity)), $types[[int]$s.SMBIOSMemoryType], $(if ($speed) { "$speed MT/s" }), (Get-RealText $s.Manufacturer), (Get-RealText $s.PartNumber))
            Add-Row (T 'Module {0}' $n) (($parts | Where-Object { $_ }) -join ' ')
        }
    }

    Add-Section 'Graphics' 1 {
        # AdapterRAM stops at 4 GB, so read the real size from the driver's registry key
        $vram = @{}
        $class = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'
        foreach ($k in @(Get-ChildItem -LiteralPath $class -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -match '^\d{4}$' })) {
            $p = Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction SilentlyContinue
            if ($p -and $p.PSObject.Properties['HardwareInformation.qwMemorySize'] -and $p.PSObject.Properties['DriverDesc']) { $vram[$p.DriverDesc] = [double]$p.'HardwareInformation.qwMemorySize' }
        }
        foreach ($g in (Get-Cim Win32_VideoController)) {
            Add-Row 'Adapter' $g.Name
            $bytes = if ($vram[$g.Name]) { $vram[$g.Name] } else { [double]$g.AdapterRAM }
            if ($bytes -gt 0) { Add-Row 'Video memory' (Format-Size $bytes) }
            Add-Row 'Driver' "$($g.DriverVersion)$(if ($g.DriverDate) { ' (' + ([datetime]$g.DriverDate).ToString('yyyy-MM-dd') + ')' })"
            if ($g.CurrentHorizontalResolution) { Add-Row 'Display' "$($g.CurrentHorizontalResolution) x $($g.CurrentVerticalResolution)$(if ($g.CurrentRefreshRate -gt 1) { ", $($g.CurrentRefreshRate) Hz" })" }
        }
    }

    Add-Section 'Storage' 1 {
        $listed = 0
        try {
            $media = @{ 3 = 'HDD'; 4 = 'SSD'; 5 = 'SCM' }
            $bus = @{ 3 = 'ATA'; 7 = 'USB'; 8 = 'RAID'; 10 = 'SAS'; 11 = 'SATA'; 12 = (T 'SD card'); 13 = 'MMC'; 14 = (T 'Virtual'); 15 = (T 'Virtual file'); 16 = (T 'Storage Spaces'); 17 = 'NVMe' }
            $health = @{ 0 = (T 'healthy'); 1 = (T 'WARNING'); 2 = (T 'UNHEALTHY') }
            foreach ($d in (Get-Cim MSFT_PhysicalDisk 'root/Microsoft/Windows/Storage' | Sort-Object { [int]$_.DeviceId })) {
                $parts = @((Format-Size ([double]$d.Size)), $bus[[int]$d.BusType], $media[[int]$d.MediaType], $health[[int]$d.HealthStatus])
                Add-Row (T 'Disk {0}' $($d.DeviceId)) "$(([string]$d.FriendlyName).Trim())`n$(($parts | Where-Object { $_ }) -join ', ')"
                $listed++
            }
        } catch { $listed = 0 }
        if ($listed -eq 0) {
            foreach ($d in (Get-Cim Win32_DiskDrive | Sort-Object Index)) { Add-Row (T 'Disk {0}' $($d.Index)) "$(([string]$d.Model).Trim())`n$(Format-Size ([double]$d.Size))" }
        }
        foreach ($v in [IO.DriveInfo]::GetDrives()) {
            if (@([IO.DriveType]::Fixed, [IO.DriveType]::Removable) -notcontains $v.DriveType -or -not $v.IsReady -or $v.TotalSize -le 0) { continue }
            $label = if ($v.VolumeLabel) { "$($v.VolumeLabel), " } else { '' }
            Add-Row (T 'Drive {0}' $($v.Name.TrimEnd('\'))) (T '{0} free of {1} ({2}{3})' $(Format-Size $v.AvailableFreeSpace) $(Format-Size $v.TotalSize) $label $($v.DriveFormat)) (100 * ($v.TotalSize - $v.AvailableFreeSpace) / $v.TotalSize)
        }
    }

    # One section per connected network adapter; the one with a gateway first
    $adapters = @()
    try {
        $adapters = @([Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() | Where-Object { $_.OperationalStatus -eq 'Up' -and $_.NetworkInterfaceType -ne 'Loopback' } | ForEach-Object {
            $ip = $_.GetIPProperties()
            $v4 = @($ip.UnicastAddresses | Where-Object { $_.Address.AddressFamily -eq 'InterNetwork' })
            if ($v4.Count) {
                $gateway = @($ip.GatewayAddresses | Where-Object { $_.Address.AddressFamily -eq 'InterNetwork' -and "$($_.Address)" -ne '0.0.0.0' } | ForEach-Object { "$($_.Address)" })
                [PSCustomObject]@{ Nic = $_; Ip = $ip; V4 = $v4; Gateway = $gateway; Order = $(if ($gateway.Count) { 0 } else { 1 }) }
            }
        } | Sort-Object Order)
    } catch { }
    if ($adapters.Count -eq 0) { Add-Section 'Network' 1 { Add-Row 'Status' (T 'No network connection found') } }
    foreach ($a in $adapters) {
        Add-Section (T 'Network: {0}' $($a.Nic.Name)) 1 {
            Add-Row 'Adapter' $a.Nic.Description
            # An unknown speed is reported as -1 or as a huge number
            if ($a.Nic.Speed -ge 1e12) { } elseif ($a.Nic.Speed -ge 1e9) { Add-Row 'Link speed' (($a.Nic.Speed / 1e9).ToString('0.#', $inv) + ' Gbps') } elseif ($a.Nic.Speed -ge 1e6) { Add-Row 'Link speed' (($a.Nic.Speed / 1e6).ToString('0', $inv) + ' Mbps') }
            Add-Row 'IPv4 address' (($a.V4 | ForEach-Object { "$($_.Address)/$($_.PrefixLength)" }) -join "`n") -Private
            $v6 = @($a.Ip.UnicastAddresses | Where-Object { $_.Address.AddressFamily -eq 'InterNetworkV6' -and -not $_.Address.IsIPv6LinkLocal } | ForEach-Object { "$($_.Address)" })
            Add-Row 'IPv6 address' ($v6 -join "`n") -Private
            Add-Row 'Gateway' ($a.Gateway -join "`n") -Private
            Add-Row 'DNS servers' (($a.Ip.DnsAddresses | Where-Object { -not $_.IsIPv6SiteLocal } | ForEach-Object { "$_" }) -join "`n") -Private
            $mac = [string]$a.Nic.GetPhysicalAddress()
            if ($mac.Length -eq 12) { Add-Row 'MAC address' (($mac -replace '(..)(?!$)', '$1-')) -Private }
        }
    }
    return [PSCustomObject]@{ Sections = $sections.ToArray(); Time = Get-Date }
}

function ConvertTo-SpecText {
    <#
    .SYNOPSIS
    Turn the sections of a spec scan into plain text for the clipboard.

    .PARAMETER IncludePrivate
    Also write the serial number and the network addresses.
    #>
    [OutputType([string])]
    param([object[]]$Sections, [switch]$IncludePrivate)
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($s in $Sections) {
        $shown = @($s.Rows | Where-Object { $IncludePrivate -or -not $_.IsPrivate })
        if ($shown.Count -eq 0) { continue }
        if ($lines.Count) { $lines.Add('') }
        $lines.Add($s.Title)
        foreach ($r in $shown) { $lines.Add(('  {0}: {1}' -f $r.Label, ($r.Value -replace '\r?\n', ', '))) }
    }
    return $lines -join "`r`n"
}
