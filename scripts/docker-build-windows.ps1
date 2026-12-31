param(
    [string]$SourceDir = '',
    [string]$OutDir = ''
)

$ErrorActionPreference = 'Stop'

# Auto-detect container vs. native Windows host paths
if (-not $SourceDir) {
    if (Test-Path 'C:\src\Cargo.toml') {
        $SourceDir = 'C:\src'
    } else {
        $SourceDir = Split-Path -Parent $PSScriptRoot
    }
}
if (-not $OutDir) {
    if (Test-Path 'C:\out') {
        $OutDir = 'C:\out'
    } else {
        $OutDir = Join-Path $SourceDir 'dist'
    }
}

# Capture caller-supplied env vars before Launch-VsDevShell can overwrite them
$savedVcpkgRoot = if ($env:VCPKG_ROOT) { $env:VCPKG_ROOT } else { 'C:\vcpkg' }
$savedLibclangPath = if ($env:LIBCLANG_PATH) { $env:LIBCLANG_PATH } else { 'C:\Program Files\LLVM\bin' }

# Ensure python3 alias works for build.py / CI scripts
if (-not (Get-Command python3 -ErrorAction SilentlyContinue) -and (Get-Command python -ErrorAction SilentlyContinue)) {
    $pythonDir = Split-Path (Get-Command python).Source -Parent
    $shimPath = Join-Path $pythonDir 'python3.exe'
    if (-not (Test-Path $shimPath)) {
        Copy-Item (Get-Command python).Source $shimPath
    }
}

# Locate MSVC x64 developer environment (container path or any local VS installation)
$vsDevShell = 'C:\BuildTools\Common7\Tools\Launch-VsDevShell.ps1'
if (-not (Test-Path $vsDevShell)) {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (Test-Path $vswhere) {
        $vsPath = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
        if ($vsPath) {
            $candidate = Join-Path $vsPath 'Common7\Tools\Launch-VsDevShell.ps1'
            if (Test-Path $candidate) {
                $vsDevShell = $candidate
            }
        }
    }
}
if (-not (Test-Path $vsDevShell)) {
    throw @"
Visual Studio C++ Build Tools (Launch-VsDevShell.ps1) not found.
Install them with:
  winget install Microsoft.VisualStudio.2022.BuildTools --override "--passive --wait --add Microsoft.VisualStudio.Workload.VCTools --add Microsoft.VisualStudio.Component.VC.Tools.x86.x64 --add Microsoft.VisualStudio.Component.Windows11SDK.22621 --includeRecommended"
"@
}
Write-Host "Using VS DevShell: $vsDevShell"
& $vsDevShell -Arch amd64 -HostArch amd64 -SkipAutomaticLocation

# Launch-VsDevShell can overwrite VCPKG_ROOT with Visual Studio's bundled copy.
$env:VCPKG_ROOT = $savedVcpkgRoot
$env:LIBCLANG_PATH = $savedLibclangPath

if (-not (Test-Path (Join-Path $env:VCPKG_ROOT 'vcpkg.exe'))) {
    throw "vcpkg.exe not found at $env:VCPKG_ROOT. Set VCPKG_ROOT to your vcpkg checkout (commit 9e593bb18ea69cc5095e012465dcd675a822ed0d) and run bootstrap-vcpkg.bat."
}
if (-not (Test-Path $env:LIBCLANG_PATH)) {
    throw "LLVM/libclang not found at $env:LIBCLANG_PATH. Set LIBCLANG_PATH or install LLVM 15.0.6."
}

Set-Location $SourceDir

# Ensure git trusts mounted repos
git config --global --add safe.directory '*'

# 1. Apply Flutter 3.24.5 dropdown patch (idempotent)
$flutterPatch = Join-Path $SourceDir '.github\patches\flutter_3.24.4_dropdown_menu_enableFilter.diff'
$flutterRoot = $env:FLUTTER_ROOT
if (-not $flutterRoot -and (Get-Command flutter -ErrorAction SilentlyContinue)) {
    $flutterRoot = Split-Path (Split-Path (Get-Command flutter).Source -Parent) -Parent
}
if (-not $flutterRoot -or -not (Test-Path $flutterRoot)) {
    throw 'Flutter SDK not found. Install Flutter 3.24.5 and add flutter\bin to PATH (or set FLUTTER_ROOT).'
}
if (Test-Path $flutterPatch) {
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

# 2. Install vcpkg dependencies
$vcpkgCache = if (Test-Path 'C:\cache\vcpkg-bincache') { 'C:\cache\vcpkg-bincache' } else { Join-Path $SourceDir 'vcpkg-bincache' }
New-Item -ItemType Directory -Force -Path $vcpkgCache | Out-Null
if (-not $env:VCPKG_BINARY_SOURCES) {
    $env:VCPKG_BINARY_SOURCES = "clear;files,$vcpkgCache,readwrite"
}
Write-Host 'Installing vcpkg dependencies (x64-windows-static)...'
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

# 6. Copy Release output to output directory
$releaseSrc = Join-Path $SourceDir 'flutter\build\windows\x64\runner\Release'
if (-not (Test-Path $releaseSrc)) {
    throw "Expected build output not found at $releaseSrc"
}

$dest = Join-Path $OutDir 'neodesk-windows-amd64'
New-Item -ItemType Directory -Force -Path $dest | Out-Null
Write-Host "Copying build artifacts to $dest..."
Copy-Item -Path (Join-Path $releaseSrc '*') -Destination $dest -Recurse -Force

Write-Host "Done. Build output is in $dest"
