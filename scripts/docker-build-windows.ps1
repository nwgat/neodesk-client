param(
    [string]$SourceDir = 'C:\src',
    [string]$OutDir = 'C:\out'
)

$ErrorActionPreference = 'Stop'

# Ensure python3 alias works for build.py / CI scripts
if (-not (Get-Command python3 -ErrorAction SilentlyContinue) -and (Get-Command python -ErrorAction SilentlyContinue)) {
    $pythonDir = Split-Path (Get-Command python).Source -Parent
    $shimPath = Join-Path $pythonDir 'python3.exe'
    if (-not (Test-Path $shimPath)) {
        Copy-Item (Get-Command python).Source $shimPath
    }
}

# Initialize MSVC x64 developer environment
$vsDevShell = 'C:\BuildTools\Common7\Tools\Launch-VsDevShell.ps1'
if (-not (Test-Path $vsDevShell)) {
    throw "Launch-VsDevShell.ps1 not found at $vsDevShell"
}
& $vsDevShell -Arch amd64 -HostArch amd64 -SkipAutomaticLocation

# Launch-VsDevShell can overwrite VCPKG_ROOT with Visual Studio's bundled copy.
$env:VCPKG_ROOT = 'C:\vcpkg'
$env:LIBCLANG_PATH = 'C:\Program Files\LLVM\bin'

Set-Location $SourceDir

# Ensure git trusts mounted repos
git config --global --add safe.directory '*'

# 1. Apply Flutter 3.24.5 dropdown patch (idempotent)
$flutterPatch = Join-Path $SourceDir '.github\patches\flutter_3.24.4_dropdown_menu_enableFilter.diff'
if (Test-Path $flutterPatch) {
    $flutterRoot = $env:FLUTTER_ROOT
    Push-Location $flutterRoot
    git apply --check $flutterPatch 2>$null
    if ($LASTEXITCODE -eq 0) {
        Write-Host 'Applying Flutter dropdown_menu patch...'
        git apply $flutterPatch
    } else {
        Write-Host 'Flutter dropdown_menu patch already applied (or skipped).'
    }
    Pop-Location
}

# 2. Install vcpkg dependencies (cached in C:\cache\vcpkg-bincache)
Write-Host 'Installing vcpkg dependencies (x64-windows-static)...'
New-Item -ItemType Directory -Force -Path 'C:\cache\vcpkg-bincache' | Out-Null
& "$env:VCPKG_ROOT\vcpkg.exe" install `
    --triplet x64-windows-static `
    "--x-install-root=$env:VCPKG_ROOT\installed"
if ($LASTEXITCODE -ne 0) {
    throw "vcpkg install failed with exit code $LASTEXITCODE"
}

# 3. Restore Flutter packages
Write-Host 'Running flutter pub get...'
Push-Location (Join-Path $SourceDir 'flutter')
flutter pub get --enforce-lockfile
if ($LASTEXITCODE -ne 0) {
    Pop-Location
    throw "flutter pub get failed with exit code $LASTEXITCODE"
}
Pop-Location

# 4. Generate flutter-rust-bridge files if missing or forced
$bridgeRs = Join-Path $SourceDir 'src\bridge_generated.rs'
$bridgeDart = Join-Path $SourceDir 'flutter\lib\generated_bridge.dart'
if ($env:REGENERATE_BRIDGE -eq '1' -or -not (Test-Path $bridgeRs) -or -not (Test-Path $bridgeDart)) {
    Write-Host 'Generating flutter-rust-bridge files...'
    & flutter_rust_bridge_codegen `
        --rust-input ./src/flutter_ffi.rs `
        --dart-output ./flutter/lib/generated_bridge.dart `
        --c-output ./flutter/macos/Runner/bridge_generated.h
    if ($LASTEXITCODE -ne 0) {
        throw "flutter_rust_bridge_codegen failed with exit code $LASTEXITCODE"
    }
    if (Test-Path './flutter/macos/Runner/bridge_generated.h') {
        Copy-Item -Force './flutter/macos/Runner/bridge_generated.h' './flutter/ios/Runner/bridge_generated.h'
    }
} else {
    Write-Host 'Using existing flutter-rust-bridge generated files.'
}

# 5. Build neodesk-client with hwcodec (x64 Windows)
$buildArgs = @('.\build.py', '--portable', '--flutter', '--skip-portable-pack', '--hwcodec')
if ($env:EXTRA_BUILD_ARGS) {
    $buildArgs += $env:EXTRA_BUILD_ARGS.Split(' ', [System.StringSplitOptions]::RemoveEmptyEntries)
}
Write-Host ("Running: python3 " + ($buildArgs -join ' '))
& python3 @buildArgs
if ($LASTEXITCODE -ne 0) {
    throw "build.py failed with exit code $LASTEXITCODE"
}

# 6. Copy Release output to mounted output directory
$releaseSrc = Join-Path $SourceDir 'flutter\build\windows\x64\runner\Release'
if (-not (Test-Path $releaseSrc)) {
    throw "Expected build output not found at $releaseSrc"
}

$dest = Join-Path $OutDir 'neodesk-windows-amd64'
New-Item -ItemType Directory -Force -Path $dest | Out-Null
Write-Host "Copying build artifacts to $dest..."
Copy-Item -Path (Join-Path $releaseSrc '*') -Destination $dest -Recurse -Force

Write-Host "Done. Build output is in $dest"
