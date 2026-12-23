"""Build ``build/winsoft.ps1`` from the files in ``src/``.

The installer has to be one file so it can run with ``irm <URL> | iex``.
The source is split for editing; this script joins it back together:

    src/header.ps1          help block and the outer param()
    $BatchInstallerMain = {     <- added by the build
    src/modules/*.ps1       in file-name order (00-Init.ps1, 10-Common.ps1, ...)
    }                           <- added by the build
    & $BatchInstallerMain ...   <- added by the build

Two placeholder lines in the modules are replaced:

    #{EmbeddedCatalogJson}  -> $EmbeddedCatalogJson = @' <src/catalog.json> '@
    #{MainWindowXaml}       -> [xml]$XAML = @" <src/ui/MainWindow.xaml> "@
    #{EmbeddedTexts}        -> $EmbeddedTextsJson = @' <src/lang/*.json, as ASCII> '@

It also writes UniGetUI bundles (open them in UniGetUI > Package Bundles):

    build/unigetui/winsoft-all.ubundle          every app in the catalog
    build/unigetui/winsoft-<preset>.ubundle     one per preset

The XAML goes into a double-quoted here-string, so ``$ScriptName`` and
``$ScriptVersion`` in it are expanded at run time.

Commands
--------
build (default)
    Validate the catalog, build, and write whatever in build/ changed.
check
    Same checks, but only report whether build/ is up to date.
    Exit code 1 when it is not (for CI or a pre-commit hook).

Examples
--------
    uv run scripts/build.py
    uv run scripts/build.py check
    uv run scripts/build.py --sort      # also sort src/catalog.json by group, name

The output is plain ASCII with CRLF line endings and no BOM: Windows
PowerShell 5.1's ``irm`` may decode a download as Latin-1.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unicodedata
import xml.etree.ElementTree as ET
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parent.parent
SRC = REPO_ROOT / "src"
HEADER = SRC / "header.ps1"
MODULES_DIR = SRC / "modules"
CATALOG = SRC / "catalog.json"
XAML = SRC / "ui" / "MainWindow.xaml"
LANG_DIR = SRC / "lang"
OUTPUT = REPO_ROOT / "build" / "winsoft.ps1"
BUNDLES_DIR = REPO_ROOT / "build" / "unigetui"

# UniGetUI bundle format (SerializableBundle.cs in Devolutions/UniGetUI)
UNIGETUI_EXPORT_VERSION = 3
UNIGETUI_INCOMPAT_INFO = (
    "Incompatible packages cannot be installed from UniGetUI, either because they came from a local source "
    "(for example Local PC) or because the package manager was unavailable. Nevertheless, they have been "
    "listed here for logging purposes."
)

CATALOG_MARK = "#{EmbeddedCatalogJson}"
XAML_MARK = "#{MainWindowXaml}"
TEXTS_MARK = "#{EmbeddedTexts}"

# Where the texts to translate are found in src/modules
PS_TEXT_RE = re.compile(
    r"\bT '((?:[^']|'')+)'"  # T 'text'
    r"|\bAdd-(?:Row|Section) '((?:[^']|'')+)'"  # labels on the This PC page
)
CS_TEXT_RE = re.compile(r'Lang\.T\("((?:[^"\\]|\\.)+)"|\ba\.Kind = "([^"]+)"')
# Tables whose fields are translated where they are shown
TABLE_MODULES = ("43-CleanRules.ps1", "49-Tweaks.ps1")
TABLE_TEXT_RE = re.compile(r"\b(?:Name|Note|Section|Level) = '((?:[^']|'')+)'")
XAML_TEXT_ATTRS = ("Text", "Content", "ToolTip", "Header")
FIELD_RE = re.compile(r"\{(\d+)[^{}]*\}")
WRAP_OPEN = "$BatchInstallerMain = {"
WRAP_CLOSE = ["}", "", "& $BatchInstallerMain -CatalogPath $CatalogPath -ValidateCatalog:([bool]$ValidateCatalog)"]

# Same pattern as Test-PackageIdSafe in 10-Common.ps1
SAFE_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._+\-]*(/[A-Za-z0-9][A-Za-z0-9._+\-]*)?$")
MANAGERS = {"winget", "pip", "choco", "chocolatey", "scoop"}
SOURCES_BY_MANAGER = {"winget": {"winget", "msstore"}}
KNOWN_APP_KEYS = {"id", "name", "manager", "source", "group", "tags", "paid", "note", "version"}
KNOWN_PRESET_KEYS = {"key", "label", "ids"}


class BuildError(Exception):
    """A problem that stops the build."""


@dataclass
class Report:
    """Catalog validation result.

    Attributes
    ----------
    errors : list of str
        Problems that stop the build (the installer would skip or break on them).
    warnings : list of str
        Suspicious but harmless entries (unknown keys, missing group, ...).
    """

    errors: list[str] = field(default_factory=list)
    warnings: list[str] = field(default_factory=list)


# ------------------------------------------------------------------------------
# File helpers
# ------------------------------------------------------------------------------
def read_lines(path: Path) -> list[str]:
    """Read a source file as lines, whatever its line endings.

    Parameters
    ----------
    path : Path
        File to read.

    Returns
    -------
    list of str
        Lines without line endings. A final newline does not add an empty line.

    Raises
    ------
    BuildError
        When the file is missing, has a BOM, or contains non-ASCII characters.
    """
    if not path.is_file():
        raise BuildError(f"{rel(path)} not found")
    data = path.read_bytes()
    if data.startswith(b"\xef\xbb\xbf"):
        raise BuildError(f"{rel(path)} starts with a UTF-8 BOM; save it without one")
    text = data.decode("utf-8", errors="replace").replace("\r\n", "\n").replace("\r", "\n")
    lines = text.split("\n")
    if lines and lines[-1] == "":
        lines.pop()
    bad = [f"{rel(path)}:{n}" for n, line in enumerate(lines, 1) if not line.isascii()]
    if bad:
        raise BuildError("non-ASCII characters (use ASCII or \\uXXXX in JSON) at " + ", ".join(bad[:10]))
    return lines


def write_text_atomic(path: Path, text: str) -> None:
    """Write a file through a temp file and rename, so a crash never leaves half a file.

    Parameters
    ----------
    path : Path
        Target file. Its folder is created when missing.
    text : str
        Content, written as-is (no newline translation, no BOM).
    """
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="ascii", newline="") as fh:
            fh.write(text)
        os.replace(tmp, path)
    except BaseException:
        Path(tmp).unlink(missing_ok=True)
        raise


def rel(path: Path) -> str:
    """Path relative to the repo root, for messages."""
    try:
        return path.resolve().relative_to(REPO_ROOT).as_posix()
    except ValueError:
        return str(path)


# ------------------------------------------------------------------------------
# Catalog
# ------------------------------------------------------------------------------
def load_catalog(path: Path) -> dict[str, Any]:
    """Load catalog.json with a readable error on bad JSON.

    Parameters
    ----------
    path : Path
        Catalog file.

    Returns
    -------
    dict
        Parsed catalog.
    """
    if not path.is_file():
        raise BuildError(f"{rel(path)} not found")
    try:
        return json.loads(path.read_text(encoding="utf-8-sig"))
    except json.JSONDecodeError as exc:
        raise BuildError(f"{rel(path)} is not valid JSON: line {exc.lineno}, column {exc.colno}: {exc.msg}") from exc


def dump_catalog(catalog: dict[str, Any]) -> list[str]:
    """Serialize the catalog the way it is stored in the .ps1.

    Parameters
    ----------
    catalog : dict
        Parsed catalog.

    Returns
    -------
    list of str
        Two-space indented, ASCII-only JSON lines. Non-ASCII characters become
        ``\\uXXXX`` escapes, which ConvertFrom-Json reads back.
    """
    return json.dumps(catalog, indent=2, ensure_ascii=True).split("\n")


def validate_catalog(catalog: Any) -> Report:
    """Check a catalog with the same rules as Read-AppCatalog.

    Parameters
    ----------
    catalog : Any
        Parsed JSON.

    Returns
    -------
    Report
        Errors and warnings found.
    """
    rep = Report()
    if not isinstance(catalog, dict):
        rep.errors.append("top level must be a JSON object")
        return rep
    if catalog.get("schema_version") != 1:
        rep.errors.append(f"schema_version is {catalog.get('schema_version')!r}, expected 1")

    apps = catalog.get("apps")
    if not isinstance(apps, list) or not apps:
        rep.errors.append("'apps' must be a non-empty list")
        apps = []

    seen: set[str] = set()
    for i, app in enumerate(apps, start=1):
        where = f"apps[{i}]"
        if not isinstance(app, dict):
            rep.errors.append(f"{where}: must be an object")
            continue
        app_id = app.get("id")
        if not isinstance(app_id, str) or not SAFE_ID_RE.match(app_id):
            rep.errors.append(f"{where}: id {app_id!r} is missing or has characters that are not allowed")
            continue
        where = f"{where} '{app_id}'"
        if app_id.lower() in seen:
            rep.errors.append(f"{where}: duplicate id (ids are case-insensitive)")
            continue
        seen.add(app_id.lower())

        manager = str(app.get("manager", "winget")).lower()
        if manager not in MANAGERS:
            rep.errors.append(f"{where}: unknown manager '{manager}'")
        source = str(app.get("source", manager)).lower()
        allowed_sources = SOURCES_BY_MANAGER.get(manager)
        if allowed_sources and source not in allowed_sources:
            rep.warnings.append(f"{where}: source '{source}' is unusual for manager '{manager}'")

        version = app.get("version")
        if version not in (None, "") and not (isinstance(version, str) and SAFE_ID_RE.match(version)):
            rep.errors.append(f"{where}: invalid pinned version {version!r}")

        if not isinstance(app.get("name"), str) or not app["name"].strip():
            rep.warnings.append(f"{where}: no name, the id will be shown")
        if not app.get("group"):
            rep.warnings.append(f"{where}: no group")
        tags = app.get("tags", [])
        if not isinstance(tags, list) or not all(isinstance(t, str) for t in tags):
            rep.errors.append(f"{where}: tags must be a list of strings")
        if "paid" in app and not isinstance(app["paid"], bool):
            rep.errors.append(f"{where}: paid must be true or false")
        unknown = set(app) - KNOWN_APP_KEYS
        if unknown:
            rep.warnings.append(f"{where}: unknown keys {sorted(unknown)} (typo?)")

    presets = catalog.get("presets", [])
    if not isinstance(presets, list):
        rep.errors.append("'presets' must be a list")
        presets = []
    preset_keys: set[str] = set()
    for p in presets:
        if not isinstance(p, dict) or not str(p.get("key", "")).strip():
            rep.errors.append("a preset has no key")
            continue
        key = p["key"]
        if key in preset_keys:
            rep.errors.append(f"preset '{key}': duplicate key")
        preset_keys.add(key)
        for pid in p.get("ids", []):
            if str(pid).lower() not in seen:
                rep.errors.append(f"preset '{key}': lists '{pid}', which is not in apps")
        unknown = set(p) - KNOWN_PRESET_KEYS
        if unknown:
            rep.warnings.append(f"preset '{key}': unknown keys {sorted(unknown)} (typo?)")
    return rep


def sort_catalog_file(path: Path) -> None:
    """Sort apps in catalog.json by group, then name (case-insensitive), in place.

    Parameters
    ----------
    path : Path
        Catalog file. Presets keep their own order.
    """
    catalog = load_catalog(path)
    catalog["apps"].sort(key=lambda a: (str(a.get("group", "")).lower(), str(a.get("name", a.get("id", ""))).lower()))
    write_text_atomic(path, "\n".join(dump_catalog(catalog)) + "\n")


# ------------------------------------------------------------------------------
# Build
# ------------------------------------------------------------------------------
def here_string(open_line: str, body: list[str], close: str, source: Path) -> list[str]:
    """Wrap lines in a PowerShell here-string.

    Parameters
    ----------
    open_line : str
        Line that opens it, ending in ``@'`` or ``@"``.
    body : list of str
        Content lines.
    close : str
        ``'@`` or ``"@``.
    source : Path
        File the body came from, for the error message.

    Returns
    -------
    list of str
        The full here-string as lines.

    Raises
    ------
    BuildError
        When a body line would end the here-string early.
    """
    for n, line in enumerate(body, 1):
        if line.startswith(close):
            raise BuildError(f"{rel(source)}:{n} starts with {close}, which would end the here-string")
    return [open_line, *body, close]


def replace_mark(parts: list[tuple[Path, list[str]]], mark: str, block: list[str]) -> None:
    """Replace the one line equal to ``mark`` with ``block``, in place.

    Parameters
    ----------
    parts : list of (Path, list of str)
        Module files and their lines.
    mark : str
        Placeholder line (surrounding spaces ignored).
    block : list of str
        Replacement lines.

    Raises
    ------
    BuildError
        When the placeholder is missing or appears more than once.
    """
    hits = [(i, j) for i, (_, lines) in enumerate(parts) for j, line in enumerate(lines) if line.strip() == mark]
    if len(hits) != 1:
        where = ", ".join(f"{rel(parts[i][0])}:{j + 1}" for i, j in hits) or "nowhere"
        raise BuildError(f"placeholder {mark} must appear exactly once in src/modules, found at {where}")
    i, j = hits[0]
    parts[i][1][j : j + 1] = block


def find_texts(catalog: dict[str, Any]) -> dict[str, str]:
    """Collect every text that is shown to the user.

    Parameters
    ----------
    catalog : dict
        Validated catalog (groups, notes and preset labels are translated too).

    Returns
    -------
    dict
        English text -> where it was first found.
    """
    found: dict[str, str] = {}
    for path in sorted(MODULES_DIR.glob("*.ps1")):
        # Comment lines may show an example call
        code = "\n".join("" if line.lstrip().startswith("#") else line for line in read_lines(path))
        where = rel(path)
        # Inside a single-quoted line of 30-ScriptGen.ps1 the quotes are doubled: (T ''text'')
        for m in re.finditer(r"\(T ''([^']+)''\)", code):
            found.setdefault(m[1], where)
        for m in PS_TEXT_RE.finditer(code.replace("(T ''", "(T_ ''")):
            found.setdefault((m[1] or m[2]).replace("''", "'"), where)
        for m in CS_TEXT_RE.finditer(code):
            found.setdefault(m[1] or m[2], where)
        if path.name in TABLE_MODULES:
            for m in TABLE_TEXT_RE.finditer(code):
                found.setdefault(m[1].replace("''", "'"), where)
    for node in ET.parse(XAML).iter():
        for attr in XAML_TEXT_ATTRS:
            text = node.get(attr, "")
            if re.search(r"[A-Za-z]{2}", text) and not text.startswith("{") and "$Script" not in text:
                found.setdefault(text, rel(XAML))
    for app in catalog["apps"]:
        for key in ("group", "note"):
            if app.get(key):
                found.setdefault(app[key], f"{rel(CATALOG)} ({app['id']})")
    for preset in catalog.get("presets", []):
        found.setdefault(preset.get("label") or preset["key"], f"{rel(CATALOG)} (preset)")
    return found


def load_texts(catalog: dict[str, Any]) -> dict[str, list[str]]:
    """Read and check the translations in src/lang.

    Parameters
    ----------
    catalog : dict
        Validated catalog.

    Returns
    -------
    dict
        Language code -> flat list: text, translation, text, translation, ...

    Raises
    ------
    BuildError
        When a text has no translation, or a translation uses other ``{0}`` fields.
    """
    needed = find_texts(catalog)
    result: dict[str, list[str]] = {}
    errors: list[str] = []
    for path in sorted(LANG_DIR.glob("*.json")):
        pairs = json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=list)
        texts: dict[str, str] = {}
        for key, value in pairs:
            if key in texts:
                errors.append(f"{rel(path)}: listed twice: {key!r}")
            if not isinstance(value, str) or not value.strip():
                errors.append(f"{rel(path)}: empty translation: {key!r}")
                continue
            # One code point per letter: consoles draw separate accents badly
            texts[key] = unicodedata.normalize("NFC", value)
            if sorted(set(FIELD_RE.findall(key))) != sorted(set(FIELD_RE.findall(value))):
                errors.append(f"{rel(path)}: the {{0}} fields differ: {key!r}")
        errors += [f"{rel(path)}: no translation for {t!r} ({where})" for t, where in needed.items() if t not in texts]
        for key in texts:
            if key not in needed:
                print(f"warning: {rel(path)}: not used any more: {key!r}", file=sys.stderr)
        result[path.stem] = [x for key in needed if key in texts and texts[key] != key for x in (key, texts[key])]
    if errors:
        raise BuildError(f"{len(errors)} problem(s) in the translations:\n  " + "\n  ".join(errors))
    return result


def build_text(catalog: dict[str, Any]) -> str:
    """Assemble the single-file installer.

    Parameters
    ----------
    catalog : dict
        Validated catalog.

    Returns
    -------
    str
        Full script with CRLF line endings and a final newline.
    """
    modules = sorted(MODULES_DIR.glob("*.ps1"), key=lambda p: p.name.lower())
    if not modules:
        raise BuildError(f"no .ps1 files in {rel(MODULES_DIR)}")
    parts = [(p, read_lines(p)) for p in modules]

    replace_mark(parts, CATALOG_MARK, here_string("$EmbeddedCatalogJson = @'", dump_catalog(catalog), "'@", CATALOG))
    texts = json.dumps(load_texts(catalog), indent=0, ensure_ascii=True).split("\n")
    replace_mark(parts, TEXTS_MARK, here_string("$EmbeddedTextsJson = @'", texts, "'@", LANG_DIR))
    replace_mark(parts, XAML_MARK, here_string('[xml]$XAML = @"', read_lines(XAML), '"@', XAML))

    lines = [*read_lines(HEADER), WRAP_OPEN]
    for _, module_lines in parts:
        lines.extend(module_lines)
    lines.extend(WRAP_CLOSE)
    return "\r\n".join(lines) + "\r\n"


def parse_check(path: Path) -> list[str]:
    """Ask Windows PowerShell to parse the built script.

    Parameters
    ----------
    path : Path
        Built script.

    Returns
    -------
    list of str
        Parse errors, empty when it parses. Empty too when no PowerShell is
        installed (a note is printed instead).
    """
    exe = shutil.which("powershell.exe") or shutil.which("pwsh")
    if not exe:
        print("note: PowerShell not found, skipped the parse check", file=sys.stderr)
        return []
    cmd = (
        "$t = $null; $e = $null; "
        "[void][System.Management.Automation.Language.Parser]::ParseFile($env:WINSOFT_PARSE_PATH, [ref]$t, [ref]$e); "
        "foreach ($x in $e) { 'line {0}: {1}' -f $x.Extent.StartLineNumber, $x.Message }"
    )
    res = subprocess.run(
        [exe, "-NoProfile", "-NonInteractive", "-Command", cmd],
        env={**os.environ, "WINSOFT_PARSE_PATH": str(path)},
        capture_output=True,
        text=True,
        timeout=120,
    )
    errors = [line for line in res.stdout.splitlines() if line.strip()]
    if res.returncode != 0 and not errors:
        errors.append(f"PowerShell exited with {res.returncode}: {res.stderr.strip()[:500]}")
    return errors


# ------------------------------------------------------------------------------
# UniGetUI bundles
# ------------------------------------------------------------------------------
def to_unigetui_package(app: dict[str, Any]) -> dict[str, Any]:
    """Turn one catalog app into a UniGetUI bundle package.

    Parameters
    ----------
    app : dict
        Validated catalog entry.

    Returns
    -------
    dict
        ``SerializablePackage`` fields: Id, Name, Version, Source, ManagerName,
        and InstallationOptions when a version is pinned.

    Notes
    -----
    UniGetUI matches ``ManagerName`` against each manager's Name (Winget,
    Chocolatey, Pip, Scoop) and ``Source`` against that manager's sources.
    A Scoop ID in "bucket/app" form is split into Source=bucket, Id=app.
    """
    manager = str(app.get("manager", "winget")).lower()
    app_id = app["id"]
    source = str(app.get("source", manager)).lower()
    if manager == "winget":
        manager_name, source = "Winget", (source if source in ("winget", "msstore") else "winget")
    elif manager in ("choco", "chocolatey"):
        manager_name, source = "Chocolatey", "community"
    elif manager == "pip":
        manager_name, source = "Pip", "pip"
    else:  # scoop
        manager_name = "Scoop"
        if "/" in app_id:
            source, app_id = app_id.split("/", 1)
        elif source in ("", "scoop"):
            source = "main"
    pin = str(app.get("version") or "")
    package: dict[str, Any] = {
        "Id": app_id,
        "Name": app.get("name") or app_id,
        "Version": pin,
        "Source": source,
        "ManagerName": manager_name,
    }
    if pin:
        package["InstallationOptions"] = {"Version": pin}
    return package


def build_bundles(catalog: dict[str, Any]) -> dict[Path, str]:
    """Build UniGetUI bundles: every app, plus one bundle per preset.

    Parameters
    ----------
    catalog : dict
        Validated catalog.

    Returns
    -------
    dict of Path to str
        Output path -> file content (JSON, LF line endings, final newline).
    """
    by_id = {a["id"].lower(): a for a in catalog["apps"]}

    def bundle(apps: list[dict[str, Any]]) -> str:
        doc = {
            "export_version": UNIGETUI_EXPORT_VERSION,
            "packages": [to_unigetui_package(a) for a in apps],
            "incompatible_packages_info": UNIGETUI_INCOMPAT_INFO,
            "incompatible_packages": [],
        }
        return json.dumps(doc, indent=2, ensure_ascii=True) + "\n"

    out = {BUNDLES_DIR / "winsoft-all.ubundle": bundle(catalog["apps"])}
    for preset in catalog.get("presets", []):
        slug = re.sub(r"[^a-z0-9]+", "-", preset["key"].lower()).strip("-")
        out[BUNDLES_DIR / f"winsoft-{slug}.ubundle"] = bundle([by_id[i.lower()] for i in preset.get("ids", [])])
    return out


def same_text(path: Path, text: str) -> bool:
    """True when ``path`` holds ``text``, ignoring CRLF vs LF (git may convert either)."""
    if not path.is_file():
        return False
    old = path.read_bytes().decode("utf-8", errors="replace")
    return old.replace("\r\n", "\n") == text.replace("\r\n", "\n")


def run(check_only: bool, do_sort: bool, do_parse: bool) -> int:
    """Validate, build and write (or compare) every output.

    Parameters
    ----------
    check_only : bool
        Only compare with the files in build/; never write.
    do_sort : bool
        Sort src/catalog.json first (ignored with ``check_only``).
    do_parse : bool
        Parse the installer with PowerShell before writing it.

    Returns
    -------
    int
        Process exit code.
    """
    if do_sort and not check_only:
        sort_catalog_file(CATALOG)

    catalog = load_catalog(CATALOG)
    rep = validate_catalog(catalog)
    for w in rep.warnings:
        print(f"warning: {w}", file=sys.stderr)
    for e in rep.errors:
        print(f"error: {e}", file=sys.stderr)
    if rep.errors:
        print(f"{len(rep.errors)} catalog error(s); nothing was built.", file=sys.stderr)
        return 1

    script = build_text(catalog)
    outputs = {OUTPUT: script, **build_bundles(catalog)}
    # Bundles from presets that no longer exist
    stale = [p for p in BUNDLES_DIR.glob("*.ubundle") if p not in outputs] if BUNDLES_DIR.is_dir() else []
    changed = [p for p, text in outputs.items() if not same_text(p, text)]
    summary = f"{len(catalog['apps'])} apps, {len(catalog.get('presets', []))} presets"

    if check_only:
        if not changed and not stale:
            print(f"build/ is up to date ({summary}, {len(outputs) - 1} bundles).")
            return 0
        for p in changed:
            print(f"out of date: {rel(p)}", file=sys.stderr)
        for p in stale:
            print(f"left over: {rel(p)}", file=sys.stderr)
        print("Run: uv run scripts/build.py", file=sys.stderr)
        return 1

    if OUTPUT in changed and do_parse:
        fd, tmp = tempfile.mkstemp(suffix=".ps1")
        os.close(fd)
        try:
            Path(tmp).write_text(script, encoding="ascii", newline="")
            errors = parse_check(Path(tmp))
        finally:
            Path(tmp).unlink(missing_ok=True)
        if errors:
            for e in errors[:20]:
                print(f"parse error: {e}", file=sys.stderr)
            print(f"{len(errors)} PowerShell parse error(s); nothing in build/ was changed.", file=sys.stderr)
            return 1

    for p in changed:
        write_text_atomic(p, outputs[p])
        print(f"wrote {rel(p)}")
    for p in stale:
        p.unlink()
        print(f"removed {rel(p)}")
    if not changed and not stale:
        print(f"build/ unchanged ({summary}).")
    else:
        print(f"Built ({summary}, {script.count(chr(10))} script lines, {len(outputs) - 1} bundles).")
    return 0


def main(argv: list[str] | None = None) -> int:
    """Command-line entry point.

    Parameters
    ----------
    argv : list of str, optional
        Arguments without the program name. Defaults to ``sys.argv[1:]``.

    Returns
    -------
    int
        Process exit code.
    """
    parser = argparse.ArgumentParser(description="Build build/winsoft.ps1 and the UniGetUI bundles from src/.")
    parser.add_argument("command", nargs="?", default="build", choices=["build", "check"])
    parser.add_argument("--sort", action="store_true", help="sort src/catalog.json by group, then name, first")
    parser.add_argument("--no-parse", action="store_true", help="skip the PowerShell parse check")
    args = parser.parse_args(argv)
    try:
        return run(check_only=args.command == "check", do_sort=args.sort, do_parse=not args.no_parse)
    except BuildError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
