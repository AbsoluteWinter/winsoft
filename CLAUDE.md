# Winsoft

Windows Software Batch Installer: a WPF GUI to install apps (winget, pip, Chocolatey, Scoop), free space taken by dev tools, and back up or restore Local Group Policy. People run it with `irm https://raw.githubusercontent.com/AbsoluteWinter/winsoft/refs/heads/main/build/winsoft.ps1 | iex`, so it must ship as one file.

## Layout

- `src/header.ps1` - comment-based help and the outer `param()`.
- `src/modules/NN-Name.ps1` - the code, joined in file-name order. The order matters: modules contain script-level code, not only functions.
- `src/catalog.json` - app list and presets.
- `src/ui/MainWindow.xaml` - the window.
- `src/lang/vi.json` - Vietnamese texts, English text -> translation. UTF-8.
- `tests/text.ps1` - tests for the translated texts, on the built script.
- `tests/specs.ps1` - tests for the This PC page, with made-up hardware.
- `tests/tweaks.ps1` - tests for the Utilities page, in a temporary registry key.
- `tests/cleanup.ps1` - tests for the cleanup, settings and policy list, on made-up folders in TEMP.
- `scripts/build.py` - joins everything into `build/winsoft.ps1` and writes the UniGetUI bundles.
- `build/winsoft.ps1` - generated, tracked, and the URL people use. Never edit it by hand.
- `build/unigetui/*.ubundle` - generated UniGetUI bundles: `winsoft-all` plus one per preset. A bundle whose preset was removed is deleted on the next build.

## Build

- `uv run scripts/build.py` - validates the catalog, builds, parses the result with Windows PowerShell, then writes the output.
- `uv run scripts/build.py check` - exits with 1 when anything in `build/` is stale.
- After any change under `src/`, rebuild and commit `src/` and `build/` together.
- Bundle format: `export_version` 3, with packages `{Id, Name, Version, Source, ManagerName}`. These follow `SerializableBundle.cs` in Devolutions/UniGetUI. ManagerName is `Winget`, `Chocolatey`, `Pip` or `Scoop`. Source is `winget`/`msstore`, `community`, `pip`, or the Scoop bucket. A pinned version goes in `InstallationOptions.Version`.
- Python is only on PATH through uv: use `uv run --no-project ...`.

## How the build joins files

- The build wraps all modules in `$BatchInstallerMain = { ... }` and appends the call that runs it. Don't put those lines in a module.
- `#{EmbeddedCatalogJson}` (in `50-Catalog.ps1`) becomes `$EmbeddedCatalogJson = @'<catalog.json>'@`.
- `#{MainWindowXaml}` (in `72-Window.ps1`) becomes `[xml]$XAML = @"<MainWindow.xaml>"@`. This is an expandable here-string: `$ScriptName` and `$ScriptVersion` in the XAML are filled in at run time, and a literal `$` needs a backtick.
- `#{EmbeddedTexts}` (in `13-Language.ps1`) becomes `$EmbeddedTextsJson`: a flat list per language, with accents as `\uXXXX`.
- The STA relaunch saves `$BatchInstallerMain.ToString()` to a temp file and runs that file, so all code has to live inside the wrapper.
- `30-ScriptGen.ps1` copies some functions into the generated install script as text (for example `${function:Ensure-WingetInstalled}`). Those functions must not depend on anything else in the GUI script.

## Window and pages

- Every `x:Name` in the XAML becomes a variable with the same name (`72-Window.ps1`).
- One page per sidebar entry: `PageApps`, `PageClean`, `PageSpecs`, `PageTweaks`, `PagePolicy`, `PageSettings`, `PageAbout`. `75-Shell.ps1` switches between them and has `Start-BackgroundJob` for work that must not block the window.
- This PC: `48-PcSpecs.ps1` reads the specs in the background without admin rights. Mark a row `-Private` when it should not be copied by default (serial number, addresses).
- Utilities: add a tweak to the list in `49-Tweaks.ps1`; the page builds itself from it. Every tweak needs `Off` (back to the Windows default). Use HKCU where Windows allows it; only `Admin` tweaks go to the elevated worker. Registry access only through the `*-Tweak*` functions, so the tests can redirect it.
- User settings: `12-Settings.ps1`, written only when the user changes something.
- The app list is grouped by `Group`. Group headers bind to `Items[0].GroupState`: the `AppGroup` object that every app of the group shares (`71-ViewModel.ps1`). This keeps a group open or closed after `$CollectionView.Refresh()`. Sort with `Set-AppSort`, which keeps the groups in A-Z order.

## Texts and languages

- Every text the user sees goes through `T`: `T 'Found {0} items' $count`. Single quotes and a literal text, or the build cannot find it. `\n` in the text is a new line. In C# use `Lang.T("...")`; in the XAML write plain English in `Text`, `Content`, `ToolTip` or `Header`.
- A new or changed text also needs its line in every `src/lang/*.json`. The build lists what is missing.
- Never translate a value the code compares (`InstallStatus`, `Level`, `Kind`, `Category`, `Group` in the catalog). Keep the English value and translate it where it is shown (`StatusText`, `LevelText`).
- The table is `$TextTable`. PowerShell ignores case in variable names, so never use that name for anything else.
- Code for another process gets its texts from `Get-WorkerCode` (code that starts with a one-line `param()`) or `Get-TextCode`. Save it with `-Encoding UTF8`: without a byte order mark, 5.1 breaks the accents.
- Changing the language closes the window and runs the script block again (`$State.Reopen`, `80-Start.ps1`). The app list and the ticks are carried over in `$ReopenApps`.
- The two messages in `00-Init.ps1` stay English: no texts are loaded yet.
- New language: `src/lang/<code>.json`, `$LanguageNames` in `13-Language.ps1`, and the list in `Read-WinsoftSettings`.

## Cleanup

- Add a cache in `43-CleanRules.ps1`. Prefer `Sub` (clean known folders only) over cleaning the whole base folder. If `Env` can move the cache and there is no `Sub`, add `Proof`.
- `Level` decides the default tick: only `Automatic` is suggested. If the user has to run a command to get it back, use `Reinstall`. If it may exist nowhere else, use `Check first`.
- `42-CleanTypes.ps1` is C# 5 and is compiled on the first scan. After a change to it, rename the `WinsoftCleanN` namespace everywhere.
- Keep these safety rules: never follow links or junctions; check `WhyUnsafe` right before deleting; rename a folder before deleting it (the in-use test); skip anything Git tracks; `dist`, `build`, `bin` and the like only when Git ignores them; never offer Docker volumes; pnpm's store only through `pnpm store prune`.

## Group Policy

- `46-GroupPolicy.ps1`. The elevated worker gets its values from a JSON file, never pasted into code, and runs LGPO.exe only with a valid Microsoft signature.
- LGPO.exe is looked for in this order: the path in the settings, the winget package, the copy Winsoft downloaded. *Install LGPO* tries winget first, then the direct download.
- LGPO only adds and overwrites. "Also remove policies added since" moves `registry.pol` aside first and puts it back if the restore fails.

## Rules

- Target Windows PowerShell 5.1: no PowerShell 7-only syntax such as `??`, `?.`, ternaries or `ForEach-Object -Parallel`.
- Source files must be plain ASCII with no BOM, because `irm` on 5.1 may decode the download as Latin-1. The build refuses non-ASCII; in JSON, write `\uXXXX` escapes. The one exception is `src/lang/*.json`, which is UTF-8 and is escaped by the build.
- The GUI runs unelevated. Only separate worker windows elevate (install script, Group Policy, compacting virtual disks, some utilities), and only when the user asks.
- Package IDs reach the generated script only after `Test-PackageIdSafe` and `ConvertTo-PsSingleQuoted`. Keep that rule for any new field.
- Catalog rules live in both `Read-AppCatalog` (`10-Common.ps1`) and `validate_catalog` (`scripts/build.py`). Change both together.
- Version bump: update `$ScriptVersion` and `$ScriptReleaseDate` in `10-Common.ps1` and the version in the `src/header.ps1` synopsis. If `AppItem` in `71-ViewModel.ps1` changes, also rename its `BatchInstallerVNN` namespace, because a PowerShell session cannot reload a changed type.
- In strings, write `${name}?` and not `$name?`: PowerShell reads the question mark as part of the name.
- Docs and code use plain ASCII punctuation.

## Checking a change

- `uv run scripts/build.py` (catalog validation and parse check).
- `powershell -NoProfile -ExecutionPolicy Bypass -File build\winsoft.ps1` opens the GUI.
- Add `-ValidateCatalog` to ask winget about every ID. This is slow: one network call per app.
