# ==============================================================================
# ViewModel.ps1 - row objects for the DataGrid
# AppItem raises PropertyChanged, so the grid updates by itself.
# The class name carries the version: a PowerShell session cannot reload a changed type.
# ==============================================================================

if (-not ('BatchInstallerV21.AppItem' -as [type])) {
    Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.ComponentModel;

namespace BatchInstallerV21
{
    public class AppItem : INotifyPropertyChanged
    {
        public event PropertyChangedEventHandler PropertyChanged;

        private void Raise(string propertyName)
        {
            PropertyChangedEventHandler handler = PropertyChanged;
            if (handler != null) { handler(this, new PropertyChangedEventArgs(propertyName)); }
        }

        public string Id { get; set; }
        public string Name { get; set; }
        public string Manager { get; set; }
        public string Source { get; set; }
        public string Group { get; set; }
        public string PinVersion { get; set; }
        public bool IsPaid { get; set; }
        public string Note { get; set; }

        // Short name of the package manager, for the Source column and filter
        public string ManagerLabel
        {
            get
            {
                string m = (Manager ?? "").ToLowerInvariant();
                if (m == "pip") { return "pip"; }
                if (m == "choco" || m == "chocolatey") { return "Chocolatey"; }
                if (m == "scoop") { return "Scoop"; }
                if ((Source ?? "").ToLowerInvariant() == "msstore") { return "Microsoft Store"; }
                return "winget";
            }
        }

        private string[] _tags = new string[0];
        public string[] Tags
        {
            get { return _tags; }
            set { _tags = value ?? new string[0]; Raise("Tags"); Raise("TagsDisplay"); Raise("IsLegacy"); }
        }
        public string TagsDisplay { get { return string.Join(", ", _tags); } }
        public bool IsLegacy
        {
            get
            {
                foreach (string t in _tags) { if (string.Equals(t, "legacy", StringComparison.OrdinalIgnoreCase)) { return true; } }
                return false;
            }
        }

        private bool _isSelected;
        public bool IsSelected
        {
            get { return _isSelected; }
            set { if (_isSelected != value) { _isSelected = value; Raise("IsSelected"); } }
        }

        private string _installStatus = "Checking...";
        public string InstallStatus
        {
            get { return _installStatus; }
            set { if (_installStatus != value) { _installStatus = value; Raise("InstallStatus"); Raise("StatusBackground"); } }
        }

        // Pill colour behind the status text
        public string StatusBackground
        {
            get
            {
                if (_installStatus == "Installed") { return "#DCFCE7"; }
                if (_installStatus == "Unknown") { return "#FEF3C7"; }
                return "#F3F4F6";
            }
        }

        private string _statusColor = "#6B7280";
        public string StatusColor
        {
            get { return _statusColor; }
            set { if (_statusColor != value) { _statusColor = value; Raise("StatusColor"); } }
        }

        private string _installedVersion = "";
        public string InstalledVersion
        {
            get { return _installedVersion; }
            set { if (_installedVersion != value) { _installedVersion = value; Raise("InstalledVersion"); } }
        }
    }
}
'@
}

function Get-AutoGroup {
    # Guess a group for apps that are not in the catalog (for example from an imported JSON)
    param([string]$Probe)
    switch -Regex ($Probe.ToLowerInvariant()) {
        "claude|anthropic|perplexity|openai|chatgpt|copilot|ollama" { return "AI & Assistants" }
        "chrome|firefox|brave|edge|opera|vivaldi|browser|adguard" { return "Browsers & Web" }
        "discord|telegram|zalo|teams|slack|zoom|thunderbird|mail|tutanota" { return "Communication & Social" }
        "code|studio|git|docker|wsl|terminal|node|python|uv|sql|postgres|postman|fiddler|dev|pip|antigravity" { return "Development & IDEs" }
        "bitwarden|keepass|protonpass|cryptomator|veracrypt|auth|portmaster|vpn" { return "Security & Privacy" }
        "tailscale|netbird|wireguard|dns|scanner|rustdesk|parsec|ultraviewer|torrent|download" { return "Networking & Remote Access" }
        "vlc|codec|music|audio|spotify|audacity|obs|kdenlive|ffmpeg|handbrake|blender|gimp|inkscape|photo|image|video" { return "Multimedia & Graphics" }
        "office|libreoffice|obsidian|pandoc|typst|pdf|calibre|kindle|ebook" { return "Office & Documents" }
        "powertoys|autohotkey|espanso|ditto|everything|listary|files|unikey|bionic" { return "Productivity & Desktop" }
        "7zip|winrar|backup|rclone|onedrive|drive|treesize|partition|ventoy|burn" { return "Storage & Backup" }
        "sysinternals|uninstall|startup|mem|hwinfo|aida64|cpu-z|gpu-z|crystaldisk|occt|fancontrol|virtualbox" { return "System & Hardware" }
        "steam|epic|gog|battle|ubisoft|minecraft|game|retroarch|ppsspp|eadesktop" { return "Gaming & Emulation" }
        "vcredist|dotnet|runtime|redist|java|xna|vclibs" { return "Runtimes & Libraries" }
    }
    return "Imported / Uncategorized"
}

function New-AppViewModel {
    <#
    .SYNOPSIS
    Create an AppItem. Missing details are taken from the catalog when the ID is known.
    #>
    param(
        [Parameter(Mandatory)][string]$Id,
        [string]$Name,
        [string]$Manager = "winget",
        [string]$Source = "winget",
        [string]$Group = "",
        [string[]]$Tags = @(),
        [bool]$IsPaid = $false,
        [string]$Note = "",
        [string]$PinVersion = "",
        [bool]$IsSelected = $false,
        [hashtable]$Lookup = @{}
    )

    $key = $Id.ToLowerInvariant()
    if ($Lookup.ContainsKey($key)) {
        $known = $Lookup[$key]
        if ([string]::IsNullOrWhiteSpace($Group)) { $Group = $known.Group }
        if ($Tags.Count -eq 0) { $Tags = $known.Tags }
        if ([string]::IsNullOrWhiteSpace($Name)) { $Name = $known.Name }
        if (-not $IsPaid) { $IsPaid = $known.IsPaid }
        if ([string]::IsNullOrWhiteSpace($Note)) { $Note = $known.Note }
        if ([string]::IsNullOrWhiteSpace($PinVersion)) { $PinVersion = $known.PinVersion }
    }
    else {
        if ([string]::IsNullOrWhiteSpace($Group)) { $Group = Get-AutoGroup -Probe "$Id $Name" }
        if ($Tags.Count -eq 0) {
            $autoTags = @("imported")
            if (-not [string]::IsNullOrWhiteSpace($Source)) { $autoTags += $Source.ToLowerInvariant() }
            if (-not [string]::IsNullOrWhiteSpace($Manager) -and $Manager.ToLowerInvariant() -ne $Source.ToLowerInvariant()) { $autoTags += $Manager.ToLowerInvariant() }
            $Tags = $autoTags
        }
    }
    if ([string]::IsNullOrWhiteSpace($Name)) { $Name = $Id }

    $item = New-Object BatchInstallerV21.AppItem
    $item.Id         = $Id
    $item.Name       = $Name
    $item.Manager    = $Manager.ToLowerInvariant()
    $item.Source     = $Source.ToLowerInvariant()
    $item.Group      = $Group
    $item.Tags       = [string[]]$Tags
    $item.IsPaid     = $IsPaid
    $item.Note       = $(if ([string]::IsNullOrWhiteSpace($Note)) { $null } else { $Note })
    $item.PinVersion = $PinVersion
    $item.IsSelected = $IsSelected
    return $item
}

function Show-Message {
    param(
        [string]$Text,
        [string]$Title = $ScriptName,
        [System.Windows.MessageBoxButton]$Buttons = [System.Windows.MessageBoxButton]::OK,
        [System.Windows.MessageBoxImage]$Icon = [System.Windows.MessageBoxImage]::Information
    )
    return [System.Windows.MessageBox]::Show($Text, $Title, $Buttons, $Icon)
}


# --- Load the catalog ---------------------------------------------------------
try {
    $Catalog = Get-SelectedCatalog
}
catch {
    Show-Message -Text "Could not load the app catalog:`n$($_.Exception.Message)`n`nCatalog: $CatalogLabel" -Title "Catalog Error" -Icon Error | Out-Null
    return
}
$PresetProfiles = $Catalog.Presets

$CatalogLookup = @{}
foreach ($entry in $Catalog.Apps) { $CatalogLookup[$entry.Id.ToLowerInvariant()] = $entry }

# --- Rows ---------------------------------------------------------------------
$Apps = New-Object 'System.Collections.ObjectModel.ObservableCollection[BatchInstallerV21.AppItem]'
foreach ($entry in $Catalog.Apps) {
    $Apps.Add((New-AppViewModel -Id $entry.Id -Name $entry.Name -Manager $entry.Manager -Source $entry.Source `
        -Group $entry.Group -Tags $entry.Tags -IsPaid $entry.IsPaid -Note $entry.Note -PinVersion $entry.PinVersion -Lookup $CatalogLookup))
}

$IsElevated = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

