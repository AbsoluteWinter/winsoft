# ==============================================================================
# ViewModel.ps1 - row objects for the DataGrid, and the state of each group header
# AppItem raises PropertyChanged, so the grid updates by itself.
# The class name carries the version: a PowerShell session cannot reload a changed type.
# ==============================================================================

if (-not ('BatchInstallerV23.AppItem' -as [type])) {
    Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.ComponentModel;

namespace BatchInstallerV23
{
    // Texts for the few strings that C# builds itself. Set from $TextTable; English when empty.
    public static class Lang
    {
        public static Dictionary<string, string> Texts;
        public static string T(string text)
        {
            string found;
            return Texts != null && Texts.TryGetValue(text, out found) ? found : text;
        }
    }

    // Header state of one group in the app list. There is one object per group name, and
    // every AppItem of that group points to it, so the header can bind to Items[0].GroupState
    // and the open/closed state survives the view refresh that rebuilds the group headers.
    public class AppGroup : INotifyPropertyChanged
    {
        private static readonly Dictionary<string, AppGroup> All = new Dictionary<string, AppGroup>(StringComparer.OrdinalIgnoreCase);

        public static AppGroup For(string name)
        {
            string key = name ?? "";
            AppGroup g;
            if (!All.TryGetValue(key, out g)) { g = new AppGroup(key); All[key] = g; }
            return g;
        }

        public static void SetAllExpanded(bool expanded)
        {
            foreach (AppGroup g in All.Values) { g.IsExpanded = expanded; }
        }

        public event PropertyChangedEventHandler PropertyChanged;

        private void Raise(string propertyName)
        {
            PropertyChangedEventHandler handler = PropertyChanged;
            if (handler != null) { handler(this, new PropertyChangedEventArgs(propertyName)); }
        }

        private AppGroup(string name) { Name = name; }

        public string Name { get; private set; }

        private bool _isExpanded = true;
        public bool IsExpanded
        {
            get { return _isExpanded; }
            set { if (_isExpanded != value) { _isExpanded = value; Raise("IsExpanded"); } }
        }

        private int _tickedCount;
        public int TickedCount { get { return _tickedCount; } }
        public string TickedText { get { return _tickedCount > 0 ? string.Format(Lang.T("{0} ticked"), _tickedCount) : ""; } }

        // Bound two-way to the header box. A click stores the toggled value here, then
        // SetCounts puts back the real state (true = all shown ticked, null = some).
        private bool? _tickState = false;
        public bool? TickState
        {
            get { return _tickState; }
            set { _tickState = value; }
        }

        public void SetCounts(int shown, int ticked)
        {
            bool? state = ticked <= 0 ? (bool?)false : (ticked >= shown ? (bool?)true : null);
            if (_tickedCount != ticked) { _tickedCount = ticked; Raise("TickedCount"); Raise("TickedText"); }
            if (_tickState != state) { _tickState = state; Raise("TickState"); }
        }
    }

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
        private string _group = "";
        public string Group
        {
            get { return _group; }
            set { _group = value ?? ""; GroupState = AppGroup.For(_group); }
        }
        public AppGroup GroupState { get; private set; }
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
            set { if (_installStatus != value) { _installStatus = value; Raise("InstallStatus"); Raise("StatusText"); Raise("StatusBackground"); } }
        }
        // InstallStatus is always English, because the code compares it; this one is for the screen
        public string StatusText { get { return Lang.T(_installStatus); } }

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
    return (T 'Imported / Uncategorized')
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

    $item = New-Object BatchInstallerV23.AppItem
    $item.Id         = $Id
    $item.Name       = $Name
    $item.Manager    = $Manager.ToLowerInvariant()
    $item.Source     = $Source.ToLowerInvariant()
    $item.Group      = T $Group
    $item.Tags       = [string[]]$Tags
    $item.IsPaid     = $IsPaid
    $item.Note       = $(if ([string]::IsNullOrWhiteSpace($Note)) { $null } else { T $Note })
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


[BatchInstallerV23.Lang]::Texts = $TextTable

# --- Load the catalog ---------------------------------------------------------
try {
    $Catalog = Get-SelectedCatalog
}
catch {
    Show-Message -Text (T 'Could not load the app catalog:\n{0}\n\nCatalog: {1}' $($_.Exception.Message) $CatalogLabel) -Title (T 'Catalog Error') -Icon Error | Out-Null
    return
}
$PresetProfiles = $Catalog.Presets

$CatalogLookup = @{}
foreach ($entry in $Catalog.Apps) { $CatalogLookup[$entry.Id.ToLowerInvariant()] = $entry }

# --- Rows ---------------------------------------------------------------------
$Apps = New-Object 'System.Collections.ObjectModel.ObservableCollection[BatchInstallerV23.AppItem]'
foreach ($entry in $Catalog.Apps) {
    $Apps.Add((New-AppViewModel -Id $entry.Id -Name $entry.Name -Manager $entry.Manager -Source $entry.Source `
        -Group $entry.Group -Tags $entry.Tags -IsPaid $entry.IsPaid -Note $entry.Note -PinVersion $entry.PinVersion -Lookup $CatalogLookup))
}

$IsElevated = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

