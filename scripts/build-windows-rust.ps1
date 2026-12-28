$ErrorActionPreference = "Stop"

$RepoRoot = Split-Path -Parent $PSScriptRoot
$TargetDir = Join-Path $RepoRoot "app\windows\ovp_ffi"
$BuiltDll = Join-Path $RepoRoot "target\release\ovp_ffi.dll"

Push-Location $RepoRoot
try {
    Write-Host "Building ovp-ffi (Release) for Windows x64..."
    cargo build --release -p ovp-ffi
    if ($LASTEXITCODE -ne 0) {
        throw "cargo build --release -p ovp-ffi failed with exit code $LASTEXITCODE"
    }
} finally {
    Pop-Location
}

if (-not (Test-Path $BuiltDll)) {
    throw "Expected DLL not found at $BuiltDll"
}

New-Item -ItemType Directory -Force -Path $TargetDir | Out-Null
$DestDll = Join-Path $TargetDir "ovp_ffi.dll"
Copy-Item -Force $BuiltDll $DestDll

$SizeMB = [Math]::Round((Get-Item $DestDll).Length / 1MB, 2)
Write-Host "Bundled ovp_ffi.dll -> $DestDll ($SizeMB MB)"
