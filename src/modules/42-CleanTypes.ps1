# ==============================================================================
# CleanTypes.ps1 - C# used by the cleanup scan and by the cleanup itself
# Compiled on the first scan, in the background. Windows PowerShell 5.1 compiles with a
# C# 5 compiler, so no newer syntax here. After a change, rename the WinsoftCleanN
# namespace everywhere: a PowerShell session cannot reload a changed type.
#
# File work goes through the Win32 API with \\?\ paths, because node_modules folders often
# pass the 260 character limit. Links and junctions are never followed.
# ==============================================================================

$CleanTypeCode = @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

namespace WinsoftClean2
{
    // Texts for what C# writes itself. Set from $TextTable; English when empty.
    public static class Lang
    {
        public static Dictionary<string, string> Texts;
        public static string T(string text, params object[] args)
        {
            string found;
            if (Texts == null || !Texts.TryGetValue(text, out found)) { found = text; }
            return args.Length > 0 ? string.Format(found, args) : found;
        }
    }

    public class CleanItem : INotifyPropertyChanged
    {
        public event PropertyChangedEventHandler PropertyChanged;
        private void Raise(string n)
        {
            PropertyChangedEventHandler h = PropertyChanged;
            if (h != null) { h(this, new PropertyChangedEventArgs(n)); }
        }

        public string Name { get; set; }
        public string Detail { get; set; }
        public string Category { get; set; }
        public string Action { get; set; }      // contents, folder, docker, pnpm, vhdx
        public string Argument { get; set; }
        public string[] Paths { get; set; }
        public string Level { get; set; }       // Automatic, Reinstall, Check first
        public string Note { get; set; }
        public bool Suggested { get; set; }
        public DateTime LastUsed { get; set; }
        public bool SizeKnown { get; set; }     // false: Size is the file on disk, not what cleaning frees

        private long _size;
        public long Size { get { return _size; } set { _size = value; Raise("Size"); Raise("SizeText"); } }
        public string SizeText { get { return SizeKnown ? Disk.Format(_size) : Lang.T("up to {0}", Disk.Format(_size)); } }

        private bool _isSelected;
        public bool IsSelected { get { return _isSelected; } set { if (_isSelected != value) { _isSelected = value; Raise("IsSelected"); } } }

        private string _result = "";
        public string Result { get { return _result; } set { _result = value ?? ""; Raise("Result"); Raise("HasResult"); } }
        public bool HasResult { get { return _result.Length > 0; } }

        public string LastUsedText
        {
            get
            {
                if (LastUsed == DateTime.MinValue) { return ""; }
                int days = (int)(DateTime.UtcNow - LastUsed).TotalDays;
                if (days <= 0) { return Lang.T("Today"); }
                if (days == 1) { return Lang.T("Yesterday"); }
                if (days < 60) { return Lang.T("{0} days ago", days); }
                if (days < 730) { return Lang.T("{0} months ago", days / 30); }
                return Lang.T("{0} years ago", days / 365);
            }
        }
        public string LevelText { get { return Lang.T(Level); } }
        public string LevelColor { get { return Level == "Automatic" ? "#15803D" : Level == "Reinstall" ? "#1D4ED8" : "#B45309"; } }
        public string LevelBackground { get { return Level == "Automatic" ? "#DCFCE7" : Level == "Reinstall" ? "#DBEAFE" : "#FEF3C7"; } }
    }

    // Shared between the window and the background work
    public class CleanProgress
    {
        public volatile bool Cancel;
        public volatile string Text = "";
    }

    public class TreeInfo
    {
        public long Bytes;
        public long Files;
        public DateTime Newest = DateTime.MinValue;
    }

    public class DeleteResult
    {
        public long Bytes;
        public int Failed;
        public string Error;
    }

    public struct Entry
    {
        public string Name;
        public bool IsDir;
        public bool IsLink;
        public bool IsReadOnly;
        public long Size;
        public DateTime Written;
    }

    public static class Disk
    {
        private const uint AttrReadOnly = 0x1, AttrDirectory = 0x10, AttrNormal = 0x80, AttrReparse = 0x400;
        private const uint TagSymlink = 0xA000000C, TagMountPoint = 0xA0000003, NameSurrogate = 0x20000000;
        private static readonly IntPtr Invalid = new IntPtr(-1);

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct FindData
        {
            public uint Attributes;
            public System.Runtime.InteropServices.ComTypes.FILETIME Created, Accessed, Written;
            public uint SizeHigh, SizeLow, Reserved0, Reserved1;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string FileName;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 14)] public string ShortName;
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct ShFileOp
        {
            public IntPtr Hwnd;
            public uint Func;
            public IntPtr From;
            public IntPtr To;
            public ushort Flags;
            public int Aborted;
            public IntPtr NameMappings;
            public IntPtr Title;
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr FindFirstFileExW(string name, int infoLevel, out FindData data, int searchOp, IntPtr filter, int flags);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool FindNextFileW(IntPtr h, out FindData data);
        [DllImport("kernel32.dll")] private static extern bool FindClose(IntPtr h);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern bool DeleteFileW(string p);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern bool RemoveDirectoryW(string p);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern bool MoveFileExW(string a, string b, int flags);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern bool SetFileAttributesW(string p, uint a);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern uint GetFileAttributesW(string p);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr CreateFileW(string p, uint access, uint share, IntPtr sec, uint disp, uint flags, IntPtr template);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern uint GetFinalPathNameByHandleW(IntPtr h, StringBuilder sb, uint len, uint flags);
        [DllImport("kernel32.dll")] private static extern bool CloseHandle(IntPtr h);
        [DllImport("shell32.dll", CharSet = CharSet.Unicode)] private static extern int SHFileOperationW(ref ShFileOp op);

        public static string Format(long b)
        {
            if (b < 1024) { return b + " B"; }
            double v = b; string[] u = { "B", "KB", "MB", "GB", "TB" }; int i = 0;
            while (v >= 1024 && i < 4) { v /= 1024; i++; }
            return v.ToString(v >= 100 || i < 2 ? "0" : "0.0", System.Globalization.CultureInfo.InvariantCulture) + " " + u[i];
        }

        public static string Long(string p)
        {
            if (p.StartsWith(@"\\?\")) { return p; }
            if (p.StartsWith(@"\\")) { return @"\\?\UNC\" + p.Substring(2); }
            return @"\\?\" + p;
        }

        public static bool Exists(string p) { return GetFileAttributesW(Long(p)) != 0xFFFFFFFF; }
        public static bool IsDirectory(string p) { uint a = GetFileAttributesW(Long(p)); return a != 0xFFFFFFFF && (a & AttrDirectory) != 0; }
        public static bool IsLink(string p) { uint a = GetFileAttributesW(Long(p)); return a != 0xFFFFFFFF && (a & AttrReparse) != 0; }

        // Entries of one folder. A folder that cannot be opened returns null.
        public static List<Entry> List(string dir)
        {
            FindData d;
            // 1 = FindExInfoBasic (no short names), 2 = FIND_FIRST_EX_LARGE_FETCH
            IntPtr h = FindFirstFileExW(Long(dir).TrimEnd('\\') + @"\*", 1, out d, 0, IntPtr.Zero, 2);
            if (h == Invalid) { return null; }
            List<Entry> list = new List<Entry>();
            try
            {
                do
                {
                    if (d.FileName == "." || d.FileName == "..") { continue; }
                    Entry e = new Entry();
                    e.Name = d.FileName;
                    e.IsDir = (d.Attributes & AttrDirectory) != 0;
                    e.IsReadOnly = (d.Attributes & AttrReadOnly) != 0;
                    // OneDrive and similar mark normal files as reparse points; only real links count
                    e.IsLink = (d.Attributes & AttrReparse) != 0 &&
                        (d.Reserved0 == TagSymlink || d.Reserved0 == TagMountPoint || (d.Reserved0 & NameSurrogate) != 0);
                    e.Size = ((long)d.SizeHigh << 32) | d.SizeLow;
                    long ft = ((long)d.Written.dwHighDateTime << 32) | (uint)d.Written.dwLowDateTime;
                    try { e.Written = DateTime.FromFileTimeUtc(ft); } catch (ArgumentOutOfRangeException) { e.Written = DateTime.MinValue; }
                    list.Add(e);
                } while (FindNextFileW(h, out d));
            }
            finally { FindClose(h); }
            return list;
        }

        public static TreeInfo Measure(string root, CleanProgress progress)
        {
            TreeInfo info = new TreeInfo();
            DateTime now = DateTime.UtcNow;
            Stack<string> todo = new Stack<string>();
            todo.Push(root);
            while (todo.Count > 0 && !progress.Cancel)
            {
                string dir = todo.Pop();
                List<Entry> entries = List(dir);
                if (entries == null) { continue; }
                foreach (Entry e in entries)
                {
                    if (e.IsLink) { continue; }
                    if (e.IsDir) { todo.Push(dir + "\\" + e.Name); continue; }
                    info.Bytes += e.Size;
                    info.Files++;
                    if (e.Written > info.Newest && e.Written <= now) { info.Newest = e.Written; }
                }
            }
            return info;
        }

        // ---- Safety -------------------------------------------------------------------

        // Where a path really is, after junctions, links and subst drives. Null when unknown.
        public static string FinalPath(string p)
        {
            // FILE_FLAG_BACKUP_SEMANTICS opens folders; access 0 only reads metadata
            IntPtr h = CreateFileW(Long(p), 0, 7, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero);
            if (h == Invalid) { return null; }
            try
            {
                StringBuilder sb = new StringBuilder(32768);
                uint n = GetFinalPathNameByHandleW(h, sb, (uint)sb.Capacity, 0);
                if (n == 0 || n >= sb.Capacity) { return null; }
                string r = sb.ToString();
                if (r.StartsWith(@"\\?\UNC\")) { return @"\\" + r.Substring(8); }
                if (r.StartsWith(@"\\?\")) { return r.Substring(4); }
                return r;
            }
            finally { CloseHandle(h); }
        }

        private static bool Under(string path, string parent)
        {
            string a = path.TrimEnd('\\') + "\\", b = parent.TrimEnd('\\') + "\\";
            return a.StartsWith(b, StringComparison.OrdinalIgnoreCase);
        }

        // Null when the folder may be cleaned, otherwise the reason why not.
        // keep: folders that must never be cleaned or lie inside a cleaned folder
        // system: folders that nothing is cleaned in
        public static string WhyUnsafe(string path, string[] keep, string[] system)
        {
            string full;
            try { full = Path.GetFullPath(path); } catch (Exception) { return Lang.T("The path is not valid"); }
            string real = FinalPath(full);
            if (real == null) { return Lang.T("The folder could not be opened"); }
            foreach (string p in new string[] { full, real })
            {
                if (p.Length < 4 || p[1] != ':' || p[2] != '\\') { return Lang.T("Not a folder on a local drive"); }
                foreach (string k in keep) { if (!string.IsNullOrEmpty(k) && Under(k, p)) { return Lang.T("It holds {0}", k); } }
                foreach (string s in system) { if (!string.IsNullOrEmpty(s) && Under(p, s)) { return Lang.T("It is a Windows system folder"); } }
            }
            return null;
        }

        // ---- Deleting -----------------------------------------------------------------

        private static void DeleteTree(string path, DeleteResult r)
        {
            // Two passes over an explicit stack: files first, then folders from the deepest up
            List<string> dirs = new List<string>();
            Stack<string> todo = new Stack<string>();
            todo.Push(path);
            while (todo.Count > 0)
            {
                string dir = todo.Pop();
                dirs.Add(dir);
                List<Entry> entries = List(dir);
                if (entries == null) { r.Failed++; continue; }
                foreach (Entry e in entries)
                {
                    string p = Long(dir + "\\" + e.Name);
                    if (e.IsReadOnly) { SetFileAttributesW(p, AttrNormal); }
                    if (e.IsDir && !e.IsLink) { todo.Push(dir + "\\" + e.Name); continue; }
                    // For a link, this removes the link and leaves its target alone
                    bool ok = e.IsDir ? RemoveDirectoryW(p) : DeleteFileW(p);
                    if (ok) { if (!e.IsLink) { r.Bytes += e.Size; } }
                    else { r.Failed++; if (r.Error == null) { r.Error = LastError(); } }
                }
            }
            for (int i = dirs.Count - 1; i >= 0; i--)
            {
                if (!RemoveDirectoryW(Long(dirs[i])) && r.Failed == 0) { r.Failed++; r.Error = LastError(); }
            }
        }

        private static string LastError() { return new Win32Exception(Marshal.GetLastWin32Error()).Message; }

        // Windows refuses to rename a folder while a program has a file open in it. So a rename
        // is an all-or-nothing "in use" test, done before the first file is deleted.
        private static string SetAside(string path, DeleteResult r)
        {
            string temp = Path.GetDirectoryName(path).TrimEnd('\\') + "\\.winsoft-del-" + Guid.NewGuid().ToString("N").Substring(0, 8);
            if (MoveFileExW(Long(path), Long(temp), 0)) { return temp; }
            r.Failed++;
            r.Error = Lang.T("In use: {0}", LastError());
            return null;
        }

        public static DeleteResult DeleteFolder(string path)
        {
            DeleteResult r = new DeleteResult();
            if (IsLink(path)) { r.Failed = 1; r.Error = Lang.T("It is a link"); return r; }
            string temp = SetAside(path, r);
            if (temp == null) { return r; }
            DeleteTree(temp, r);
            // Give what is left its own name back, so the user finds it where it was
            if (r.Failed > 0 && Exists(temp)) { MoveFileExW(Long(temp), Long(path), 0); }
            return r;
        }

        public static DeleteResult RecycleFolder(string path, IntPtr hwnd, CleanProgress progress)
        {
            DeleteResult r = new DeleteResult();
            if (IsLink(path)) { r.Failed = 1; r.Error = Lang.T("It is a link"); return r; }
            long bytes = Measure(path, progress).Bytes;
            if (progress.Cancel) { return r; }
            string temp = SetAside(path, r);
            if (temp == null) { return r; }
            if (!MoveFileExW(Long(temp), Long(path), 0)) { r.Failed++; r.Error = Lang.T("It is now named {0}: {1}", temp, LastError()); return r; }

            ShFileOp op = new ShFileOp();
            op.Hwnd = hwnd;
            op.Func = 3;    // FO_DELETE
            // ALLOWUNDO | NOCONFIRMATION | SILENT | NOERRORUI | WANTNUKEWARNING: the last one makes
            // Windows ask first when a folder is too big for the Recycle Bin
            op.Flags = 0x0040 | 0x0010 | 0x0004 | 0x0400 | 0x4000;
            op.From = Marshal.StringToHGlobalUni(path + "\0");  // the list ends with two nulls
            int code;
            try { code = SHFileOperationW(ref op); }
            finally { Marshal.FreeHGlobal(op.From); }
            if (!Exists(path)) { r.Bytes = bytes; return r; }
            r.Failed++;
            r.Error = op.Aborted != 0 ? Lang.T("Cancelled") : Lang.T("The Recycle Bin did not accept it (code {0})", code);
            return r;
        }

        // Empty a cache folder but keep the folder itself, which may be a junction to another drive
        public static DeleteResult ClearFolder(string path, bool recycle, IntPtr hwnd, CleanProgress progress)
        {
            DeleteResult total = new DeleteResult();
            List<Entry> entries = List(path);
            if (entries == null) { total.Failed = 1; total.Error = Lang.T("The folder could not be opened"); return total; }
            foreach (Entry e in entries)
            {
                if (progress.Cancel) { break; }
                string p = path.TrimEnd('\\') + "\\" + e.Name;
                if (e.IsLink) { continue; }
                DeleteResult r = new DeleteResult();
                if (recycle && e.IsDir) { r = RecycleFolder(p, hwnd, progress); }
                else if (e.IsDir) { r = DeleteFolder(p); }
                else
                {
                    if (e.IsReadOnly) { SetFileAttributesW(Long(p), AttrNormal); }
                    if (DeleteFileW(Long(p))) { r.Bytes = e.Size; } else { r.Failed = 1; r.Error = LastError(); }
                }
                total.Bytes += r.Bytes;
                total.Failed += r.Failed;
                if (total.Error == null) { total.Error = r.Error; }
            }
            return total;
        }
    }

    public class ToolResult { public int Code = -1; public string Out = ""; public bool TimedOut; }

    public static class Tool
    {
        // Run a console program without a window. Output is read on other threads, so a full
        // pipe cannot block it, and a program that hangs is stopped after the timeout.
        public static ToolResult Run(string exe, string[] args, int timeoutMs)
        {
            StringBuilder line = new StringBuilder();
            foreach (string a in args)
            {
                if (a.IndexOf('"') >= 0) { throw new ArgumentException("Quote in argument"); }
                if (line.Length > 0) { line.Append(' '); }
                line.Append('"').Append(a.EndsWith("\\") ? a + "\\" : a).Append('"');
            }
            ProcessStartInfo si = new ProcessStartInfo(exe, line.ToString());
            si.UseShellExecute = false; si.CreateNoWindow = true;
            si.RedirectStandardOutput = true; si.RedirectStandardError = true;
            si.StandardOutputEncoding = Encoding.UTF8;
            si.EnvironmentVariables["GIT_OPTIONAL_LOCKS"] = "0";
            si.EnvironmentVariables["WSL_UTF8"] = "1";
            ToolResult r = new ToolResult();
            StringBuilder o = new StringBuilder();
            using (Process p = new Process())
            {
                p.StartInfo = si;
                p.OutputDataReceived += delegate(object s, DataReceivedEventArgs e) { if (e.Data != null) { lock (o) { o.Append(e.Data).Append('\n'); } } };
                p.ErrorDataReceived += delegate(object s, DataReceivedEventArgs e) { };
                p.Start();
                p.BeginOutputReadLine(); p.BeginErrorReadLine();
                if (!p.WaitForExit(timeoutMs)) { r.TimedOut = true; try { p.Kill(); } catch (Exception) { } return r; }
                p.WaitForExit();    // flushes the output handlers
                r.Code = p.ExitCode;
            }
            lock (o) { r.Out = o.ToString(); }
            return r;
        }
    }

    public class Artifact
    {
        public string Kind;
        public string Path;
        public string Project;
        public bool InGit;          // the project folder has a .git
        public bool NeedsGit;       // only offered when Git ignores the folder (dist, build, bin...)
        public bool HasManifest = true;
    }

    // Walks project folders and finds what builds and package managers left behind
    public class ProjectWalker
    {
        private class Node { public string Path; public string Project; public bool InGit; public int Depth; }

        public readonly List<Artifact> Found = new List<Artifact>();
        public readonly Dictionary<string, DateTime> Newest = new Dictionary<string, DateTime>(StringComparer.OrdinalIgnoreCase);

        private static HashSet<string> Set(string names)
        {
            return new HashSet<string>(names.Split(' '), StringComparer.OrdinalIgnoreCase);
        }
        private static readonly HashSet<string> Skip = Set(".git .hg .svn $RECYCLE.BIN Windows ProgramData AppData");
        private static readonly HashSet<string> SkipSpaced = new HashSet<string>(
            new string[] { "System Volume Information", "Program Files", "Program Files (x86)" }, StringComparer.OrdinalIgnoreCase);
        private static readonly HashSet<string> Markers = Set("package.json pyproject.toml setup.py requirements.txt Pipfile Cargo.toml go.mod pom.xml build.gradle build.gradle.kts pubspec.yaml composer.json");
        private static readonly HashSet<string> PyCaches = Set("__pycache__ .pytest_cache .mypy_cache .ruff_cache");
        private static readonly HashSet<string> WebCaches = Set(".next .nuxt .svelte-kit .turbo .parcel-cache .angular .astro");
        private static readonly HashSet<string> Outputs = Set("dist build out coverage");
        private static readonly HashSet<string> PyManifests = Set("pyproject.toml requirements.txt setup.py Pipfile environment.yml");

        private static bool HasAny(HashSet<string> files, params string[] names)
        {
            foreach (string n in names) { if (files.Contains(n)) { return true; } }
            return false;
        }

        private static Artifact Classify(string dir, string name, HashSet<string> files, bool dotnet)
        {
            Artifact a = new Artifact();
            a.Path = dir + "\\" + name;
            string n = name.ToLowerInvariant();
            bool node = files.Contains("package.json");
            bool gradle = HasAny(files, "build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts");
            if (n.StartsWith(".winsoft-del-")) { a.Kind = "Unfinished cleanup"; return a; }
            if (n == "node_modules" && node) { a.Kind = "node_modules"; return a; }
            if ((n == ".venv" || n == "venv" || n == "env") && Disk.Exists(a.Path + "\\pyvenv.cfg"))
            {
                a.Kind = "Python environment";
                a.HasManifest = false;
                foreach (string f in files) { if (PyManifests.Contains(f) || f.StartsWith("requirements", StringComparison.OrdinalIgnoreCase)) { a.HasManifest = true; } }
                return a;
            }
            if (PyCaches.Contains(n)) { a.Kind = "Python caches"; return a; }
            if ((n == ".tox" && HasAny(files, "tox.ini", "pyproject.toml", "setup.cfg")) || (n == ".nox" && files.Contains("noxfile.py")))
            { a.Kind = "Python test environments"; return a; }
            if (n == "target" && files.Contains("Cargo.toml")) { a.Kind = "Rust build (target)"; return a; }
            if (n == "target" && files.Contains("pom.xml")) { a.Kind = "Maven build (target)"; a.NeedsGit = true; return a; }
            if (n == ".gradle" && gradle) { a.Kind = "Gradle project cache"; return a; }
            if (n == ".dart_tool" && files.Contains("pubspec.yaml")) { a.Kind = "Dart tool cache"; return a; }
            if (WebCaches.Contains(n) && node) { a.Kind = "Web framework cache"; return a; }
            if ((n == "obj" || n == "bin") && dotnet) { a.Kind = ".NET build (bin, obj)"; a.NeedsGit = true; return a; }
            if (Outputs.Contains(n) && (node || gradle || HasAny(files, "pyproject.toml", "setup.py", "pubspec.yaml")))
            { a.Kind = "Build output"; a.NeedsGit = true; return a; }
            return null;
        }

        public void Walk(string root, CleanProgress progress)
        {
            DateTime now = DateTime.UtcNow;
            Stack<Node> todo = new Stack<Node>();
            Node first = new Node();
            first.Path = root.TrimEnd('\\');
            todo.Push(first);
            while (todo.Count > 0 && !progress.Cancel)
            {
                Node node = todo.Pop();
                List<Entry> entries = Disk.List(node.Path);
                if (entries == null) { continue; }
                HashSet<string> files = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                bool git = false, marker = false, dotnet = false;
                DateTime newest = DateTime.MinValue;
                foreach (Entry e in entries)
                {
                    if (e.Name.Equals(".git", StringComparison.OrdinalIgnoreCase)) { git = true; }
                    if (e.IsDir) { continue; }
                    files.Add(e.Name);
                    if (Markers.Contains(e.Name)) { marker = true; }
                    if (e.Name.EndsWith("proj", StringComparison.OrdinalIgnoreCase) &&
                        (e.Name.EndsWith(".csproj", StringComparison.OrdinalIgnoreCase) || e.Name.EndsWith(".fsproj", StringComparison.OrdinalIgnoreCase) ||
                         e.Name.EndsWith(".vbproj", StringComparison.OrdinalIgnoreCase))) { dotnet = true; marker = true; }
                    if (e.Written > newest && e.Written <= now) { newest = e.Written; }
                }
                if (git) { node.Project = node.Path; node.InGit = true; }
                else if (node.Project == null && marker) { node.Project = node.Path; }
                if (node.Project != null)
                {
                    progress.Text = node.Project;
                    DateTime seen;
                    if (!Newest.TryGetValue(node.Project, out seen) || newest > seen) { Newest[node.Project] = newest; }
                }

                foreach (Entry e in entries)
                {
                    if (!e.IsDir || e.IsLink || Skip.Contains(e.Name) || SkipSpaced.Contains(e.Name)) { continue; }
                    Artifact a = Classify(node.Path, e.Name, files, dotnet);
                    if (a != null)
                    {
                        a.Project = node.Project ?? node.Path;
                        a.InGit = node.InGit;
                        // Outside Git nobody can say whether dist or bin is generated, so leave it alone
                        if (!a.NeedsGit || a.InGit) { Found.Add(a); continue; }
                    }
                    if (node.Depth >= 24) { continue; }
                    // A node_modules or venv without its marker file is still not worth walking
                    if (e.Name.Equals("node_modules", StringComparison.OrdinalIgnoreCase) || e.Name.Equals("site-packages", StringComparison.OrdinalIgnoreCase)) { continue; }
                    Node child = new Node();
                    child.Path = node.Path + "\\" + e.Name; child.Project = node.Project; child.InGit = node.InGit; child.Depth = node.Depth + 1;
                    todo.Push(child);
                }
            }
        }
    }
}
'@
