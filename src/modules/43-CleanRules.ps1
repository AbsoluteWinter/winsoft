# ==============================================================================
# CleanRules.ps1 - which caches the cleanup knows
#
# Fields: Name, Category, Level, Note, Path, and optionally
#   Env / EnvSub  environment variable that moves the cache, and the part below it
#   Proof         names that must exist in a folder that came from Env, in case the variable
#                 points at something that is not a cache (wildcards allowed)
#   Sub           clean only these folders below the base (wildcards allowed)
#   Each          list every matching Sub folder as its own row
# Level: Automatic   the tool fetches or rebuilds it by itself; ticked by default
#        Reinstall   comes back only after an install or download command
#        Check first may hold something that exists nowhere else
# ==============================================================================

$CleanRules = @(
    # --- Package caches
    @{ Name = 'uv cache'; Category = 'Package caches'; Level = 'Automatic'; Env = 'UV_CACHE_DIR'; Proof = @('CACHEDIR.TAG'); Path = '%LOCALAPPDATA%\uv\cache'
       Note = 'Packages are downloaded again when needed. Files that a .venv on the same drive still uses stay on disk, so less space may be freed.' }
    @{ Name = 'pip cache'; Category = 'Package caches'; Level = 'Automatic'; Env = 'PIP_CACHE_DIR'; Path = '%LOCALAPPDATA%\pip\cache'; Sub = @('http', 'http-v2', 'wheels', 'selfcheck'); Note = 'Packages are downloaded again when needed.' }
    @{ Name = 'Poetry cache'; Category = 'Package caches'; Level = 'Automatic'; Env = 'POETRY_CACHE_DIR'; Path = '%LOCALAPPDATA%\pypoetry\Cache'; Sub = @('cache', 'artifacts'); Note = 'Virtual environments made by Poetry are kept.' }
    @{ Name = 'pre-commit hooks'; Category = 'Package caches'; Level = 'Automatic'; Env = 'PRE_COMMIT_HOME'; Proof = @('db.db'); Path = '%USERPROFILE%\.cache\pre-commit'; Note = 'Hooks are installed again on the next commit, which needs internet.' }
    @{ Name = 'npm cache'; Category = 'Package caches'; Level = 'Automatic'; Env = 'npm_config_cache'; Path = '%LOCALAPPDATA%\npm-cache'; Sub = @('_cacache', '_logs'); Note = 'Packages are downloaded again when needed.' }
    @{ Name = 'npx packages'; Category = 'Package caches'; Level = 'Reinstall'; Env = 'npm_config_cache'; Path = '%LOCALAPPDATA%\npm-cache'; Sub = @('_npx'); Note = 'Tools started with npx, including MCP servers. Close programs that use them first; npx downloads them again.' }
    @{ Name = 'Yarn cache'; Category = 'Package caches'; Level = 'Automatic'; Path = '%LOCALAPPDATA%\Yarn'; Sub = @('Cache', 'Berry\cache'); Note = 'Packages are downloaded again when needed.' }
    @{ Name = 'pnpm metadata cache'; Category = 'Package caches'; Level = 'Automatic'; Path = '%LOCALAPPDATA%\pnpm-cache'; Note = 'Package information is downloaded again when needed.' }
    @{ Name = 'Bun cache'; Category = 'Package caches'; Level = 'Automatic'; Env = 'BUN_INSTALL_CACHE_DIR'; Proof = @('*@*'); Path = '%USERPROFILE%\.bun\install\cache'; Note = 'Packages are downloaded again when needed.' }
    @{ Name = 'Deno cache'; Category = 'Package caches'; Level = 'Automatic'; Env = 'DENO_DIR'; Path = '%LOCALAPPDATA%\deno'; Sub = @('deps', 'gen', 'npm', 'remote'); Note = 'Modules are downloaded again when needed. Saved local storage is kept.' }
    @{ Name = 'Cargo registry and git checkouts'; Category = 'Package caches'; Level = 'Automatic'; Env = 'CARGO_HOME'; Path = '%USERPROFILE%\.cargo'; Sub = @('registry\cache', 'registry\src', 'git\checkouts', 'git\db'); Note = 'Crates are downloaded again on the next build. Installed programs are kept.' }
    @{ Name = 'sccache'; Category = 'Package caches'; Level = 'Automatic'; Path = '%LOCALAPPDATA%\Mozilla\sccache\cache'; Note = 'The next build is slower.' }
    @{ Name = 'Go build cache'; Category = 'Package caches'; Level = 'Automatic'; Env = 'GOCACHE'; Path = '%LOCALAPPDATA%\go-build'; Sub = @('[0-9a-f][0-9a-f]', 'fuzz'); Note = 'The next build is slower.' }
    @{ Name = 'Go modules'; Category = 'Package caches'; Level = 'Automatic'; Env = 'GOPATH'; EnvSub = 'pkg\mod'; Path = '%USERPROFILE%\go\pkg\mod'; Note = 'Modules are downloaded again on the next build.' }
    @{ Name = 'Gradle caches'; Category = 'Package caches'; Level = 'Automatic'; Env = 'GRADLE_USER_HOME'; Path = '%USERPROFILE%\.gradle'; Sub = @('caches', 'wrapper\dists'); Note = 'Gradle and its dependencies are downloaded again on the next build.' }
    @{ Name = 'Maven repository'; Category = 'Package caches'; Level = 'Check first'; Path = '%USERPROFILE%\.m2\repository'; Note = 'Downloads come back by themselves, but packages you made with "mvn install" exist only here.' }
    @{ Name = 'NuGet packages'; Category = 'Package caches'; Level = 'Automatic'; Env = 'NUGET_PACKAGES'; Proof = @('*\*\*.nupkg.metadata'); Path = '%USERPROFILE%\.nuget\packages'; Note = 'Packages are restored on the next build.' }
    @{ Name = 'NuGet download cache'; Category = 'Package caches'; Level = 'Automatic'; Path = '%LOCALAPPDATA%\NuGet'; Sub = @('v3-cache', 'plugins-cache'); Note = 'Packages are downloaded again when needed.' }
    @{ Name = 'Composer cache'; Category = 'Package caches'; Level = 'Automatic'; Env = 'COMPOSER_CACHE_DIR'; Path = '%LOCALAPPDATA%\Composer'; Sub = @('files', 'repo', 'vcs'); Note = 'Packages are downloaded again when needed.' }
    @{ Name = 'Dart and Flutter packages'; Category = 'Package caches'; Level = 'Reinstall'; Env = 'PUB_CACHE'; Path = '%LOCALAPPDATA%\Pub\Cache'; Sub = @('hosted', 'git'); Note = 'Run "flutter pub get" or "dart pub get" in each project afterwards.' }
    @{ Name = 'vcpkg binary cache'; Category = 'Package caches'; Level = 'Automatic'; Path = '%LOCALAPPDATA%\vcpkg\archives'; Note = 'Libraries are compiled again when needed, which can take long.' }
    @{ Name = 'Scoop downloads'; Category = 'Package caches'; Level = 'Automatic'; Env = 'SCOOP'; EnvSub = 'cache'; Path = '%USERPROFILE%\scoop\cache'; Note = 'Installers of apps that are already installed.' }
    @{ Name = 'Chocolatey downloads'; Category = 'Package caches'; Level = 'Automatic'; Path = '%TEMP%\chocolatey'; Note = 'Installers of apps that are already installed.' }
    @{ Name = 'winget downloads'; Category = 'Package caches'; Level = 'Automatic'; Path = '%TEMP%\WinGet'; Note = 'Installers of apps that are already installed.' }

    # --- Editors and AI
    @{ Name = 'VS Code cache'; Category = 'Editors and AI'; Level = 'Automatic'; Path = '%APPDATA%\Code'; Sub = @('Cache', 'CachedData', 'CachedExtensionVSIXs', 'Code Cache', 'GPUCache', 'Service Worker\CacheStorage', 'logs'); Note = 'Settings, extensions and unsaved files are kept. Close VS Code first.' }
    @{ Name = 'VS Code Insiders cache'; Category = 'Editors and AI'; Level = 'Automatic'; Path = '%APPDATA%\Code - Insiders'; Sub = @('Cache', 'CachedData', 'CachedExtensionVSIXs', 'Code Cache', 'GPUCache', 'Service Worker\CacheStorage', 'logs'); Note = 'Settings, extensions and unsaved files are kept. Close VS Code first.' }
    @{ Name = 'Cursor cache'; Category = 'Editors and AI'; Level = 'Automatic'; Path = '%APPDATA%\Cursor'; Sub = @('Cache', 'CachedData', 'CachedExtensionVSIXs', 'Code Cache', 'GPUCache', 'Service Worker\CacheStorage', 'logs'); Note = 'Settings, extensions and chats are kept. Close Cursor first.' }
    @{ Name = 'VS Code C++ index'; Category = 'Editors and AI'; Level = 'Automatic'; Path = '%LOCALAPPDATA%\Microsoft\vscode-cpptools\ipch'; Note = 'IntelliSense builds it again.' }
    @{ Name = 'JetBrains caches'; Category = 'Editors and AI'; Level = 'Automatic'; Path = '%LOCALAPPDATA%\JetBrains'; Sub = @('*\caches', '*\index', '*\log', '*\tmp'); Note = 'The IDE indexes projects again. Settings and Local History are kept. Close the IDE first.' }
    @{ Name = 'Electron downloads'; Category = 'Editors and AI'; Level = 'Automatic'; Path = '%LOCALAPPDATA%'; Sub = @('electron\Cache', 'electron-builder\Cache'); Note = 'Downloaded again on the next install or build.' }
    @{ Name = 'Playwright browsers'; Category = 'Editors and AI'; Level = 'Reinstall'; Env = 'PLAYWRIGHT_BROWSERS_PATH'; Path = '%LOCALAPPDATA%\ms-playwright'; Sub = @('chromium*', 'firefox*', 'webkit*', 'ffmpeg*', 'winldd*'); Note = 'Run "playwright install" afterwards.' }
    @{ Name = 'Puppeteer browsers'; Category = 'Editors and AI'; Level = 'Reinstall'; Env = 'PUPPETEER_CACHE_DIR'; Path = '%USERPROFILE%\.cache\puppeteer'; Sub = @('chrome*', 'firefox*'); Note = 'Run "npx puppeteer browsers install" afterwards.' }
    @{ Name = 'Cypress'; Category = 'Editors and AI'; Level = 'Reinstall'; Path = '%LOCALAPPDATA%\Cypress\Cache'; Note = 'Run "npx cypress install" afterwards.' }
    @{ Name = 'Hugging Face'; Category = 'Editors and AI'; Level = 'Reinstall'; Env = 'HF_HOME'; Path = '%USERPROFILE%\.cache\huggingface'; Sub = @('hub\models--*', 'hub\datasets--*', 'hub\spaces--*'); Each = $true; Note = 'Downloaded again the next time code asks for it. Gated models need access again.' }
    @{ Name = 'Hugging Face transfer cache'; Category = 'Editors and AI'; Level = 'Automatic'; Env = 'HF_HOME'; Path = '%USERPROFILE%\.cache\huggingface'; Sub = @('xet'); Note = 'Only speeds up later downloads.' }
    @{ Name = 'PyTorch models'; Category = 'Editors and AI'; Level = 'Reinstall'; Env = 'TORCH_HOME'; Path = '%USERPROFILE%\.cache\torch'; Sub = @('hub'); Note = 'Downloaded again the next time code asks for it.' }
    @{ Name = 'Whisper models'; Category = 'Editors and AI'; Level = 'Reinstall'; Path = '%USERPROFILE%\.cache\whisper'; Note = 'Downloaded again the next time Whisper runs.' }
    @{ Name = 'Ollama models (all)'; Category = 'Editors and AI'; Level = 'Check first'; Env = 'OLLAMA_MODELS'; Path = '%USERPROFILE%\.ollama\models'; Sub = @('blobs', 'manifests'); Note = 'Removes every model, also ones you built from a Modelfile. For one model, use "ollama rm <name>". Quit Ollama first.' }
    @{ Name = 'LM Studio'; Category = 'Editors and AI'; Level = 'Check first'; Path = '%USERPROFILE%\.lmstudio\models'; Sub = @('*\*'); Each = $true; Note = 'Download it again in LM Studio. Models you added yourself exist only here.' }
)
