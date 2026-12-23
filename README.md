# Windows Software Batch Installer

Script to install apps (run in powershell)

```shell
irm https://raw.githubusercontent.com/AbsoluteWinter/winsoft/refs/heads/main/build/winsoft.ps1 | iex
```

### What it does

- **Install apps**: pick apps and install them with winget, pip, Chocolatey or Scoop.
- **Free up space**: find and clean what dev tools leave behind: package caches (uv, pip, npm, Cargo, Gradle, NuGet...), project folders (`node_modules`, `.venv`, `target`, `__pycache__`...), Docker, WSL virtual disks, and editor and AI caches. The scan only reads. Files tracked by Git, Docker volumes and folders in use are left alone.
- **This PC**: shows the specs of the computer (Windows, processor, memory, graphics, storage, network). *Copy specs* leaves out the serial number and network addresses unless you ask for them.
- **Utilities**: turns Windows settings on and off: classic right-click menu, file extensions, hidden files, Explorer opening to This PC, *Open PowerShell/CMD Here*, new text and PowerShell files, running `.ps1` files with a double-click, long paths, desktop Spotlight, Widgets. Every change can be undone on the same page.
- **Group Policy**: back up and restore Local Group Policy with Microsoft's LGPO.exe. A restore backs up the current policy first.
- **Settings**: language (English or Vietnamese; follows Windows until you choose), delete for good or use the Recycle Bin, which project folders to scan, where policy backups go. Kept in `%APPDATA%\Winsoft\settings.json`.

### UniGetUI bundles

The same app list is also available as [UniGetUI](https://github.com/Devolutions/UniGetUI) bundles. Download one, then open it in UniGetUI under **Package Bundles > Open bundle**:

- [winsoft-all.ubundle](build/unigetui/winsoft-all.ubundle): every app in the catalog. Tick the ones you want.
- [winsoft-freshwindows.ubundle](build/unigetui/winsoft-freshwindows.ubundle): the Fresh Windows Setup preset.
- [winsoft-devworkstation.ubundle](build/unigetui/winsoft-devworkstation.ubundle): the Developer Setup preset.

## Development

`build/winsoft.ps1` is built from the files in `src/`, so the installer can still run as one file with `irm | iex`. Don't edit `build/winsoft.ps1` by hand: change `src/` and rebuild.

```
src/
  header.ps1           help block and the script's parameters
  catalog.json         app list and presets
  ui/MainWindow.xaml   the window
  lang/vi.json         the Vietnamese texts
  modules/*.ps1        the code, joined in file-name order (00-Init, 10-Common, ...)
scripts/build.py       joins it all into build/winsoft.ps1 and writes the UniGetUI bundles
build/winsoft.ps1      the file people download (tracked)
build/unigetui/        UniGetUI bundles: all apps, plus one per preset (tracked)
```

Build (needs [uv](https://docs.astral.sh/uv/) or Python 3.10+):

```shell
uv run scripts/build.py
```

The build checks `catalog.json` first and stops on errors such as a bad or repeated ID, an unknown manager, or a preset that lists a missing app. It also has Windows PowerShell parse the result, and only then writes `build/winsoft.ps1` and the bundles in `build/unigetui/`. Commit `src/` and `build/` together.

| Command | What it does |
| --- | --- |
| `uv run scripts/build.py check` | Exits with 1 if anything in `build/` is out of date (for CI or a pre-commit hook) |
| `uv run scripts/build.py --sort` | Sorts `src/catalog.json` by group, then name, then builds |
| `uv run scripts/build.py --no-parse` | Skips the PowerShell parse check (for machines without PowerShell) |

Test the cleanup on made-up folders in TEMP: `powershell -NoProfile -ExecutionPolicy Bypass -File tests\cleanup.ps1`.

To test without building, run the built file: `powershell -NoProfile -ExecutionPolicy Bypass -File build\winsoft.ps1`.

### Texts and languages

The English text in the code is the key, and `src/lang/vi.json` holds its translation. The build stops when a text has no translation, or when its `{0}` fields differ. That includes app groups, notes and preset names in the catalog.

To correct a translation, change `src/lang/vi.json` and build. Test: `powershell -NoProfile -ExecutionPolicy Bypass -File tests\text.ps1`.

### Adding an app

Add an entry to `apps` in `src/catalog.json`, then build:

```json
{
  "id": "Git.Git",
  "name": "Git",
  "manager": "winget",
  "source": "winget",
  "group": "Development & IDEs",
  "tags": ["git", "vcs"],
  "paid": false,
  "note": "optional note",
  "version": "optional pinned version"
}
```

- `manager`: `winget`, `pip`, `choco` or `scoop`.
- `source` (winget only): `winget` or `msstore`.
- `id` must be unique, ignoring case.
- A new `group` or `note` also needs a translation in `src/lang/vi.json`.

To check that every winget ID still exists, run the installer with `-ValidateCatalog`.
