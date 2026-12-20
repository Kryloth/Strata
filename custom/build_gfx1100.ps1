<#
.SYNOPSIS
  Build Strata's HIP engine natively for RX 7900 GRE (gfx1100) and stage a self-contained runnable folder.
.EXAMPLE
  .\custom\build_gfx1100.ps1                       # Qwen4-35B-A3B (q4_lite)
  .\custom\build_gfx1100.ps1 -Geometry flash_next  # Flash-Next / default geometry
  .\custom\build_gfx1100.ps1 -Tests                # Include HIP oracle unit tests
#>
[CmdletBinding()]
param(
    [string]$Geometry = "q4_lite",
    [string]$GeometryFile = "",
    [string]$Archs = "gfx1100",
    [switch]$Tests,
    [switch]$Portable,
    [switch]$Clean,
    [switch]$NoStage,
    [string[]]$ExtraCMakeArgs = @()
)

$ErrorActionPreference = "Stop"
$RepoRoot = Split-Path -Parent $PSScriptRoot
$VenvDir = Join-Path $RepoRoot ".rocm-win"

# 1. Ensure ROCm SDK venv is ready
& (Join-Path $PSScriptRoot "setup_rocm_venv.ps1") -Archs $Archs
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

$rocmSdkExe = Join-Path $VenvDir "Scripts\rocm-sdk.exe"
$rocmRoot = (& $rocmSdkExe path --root).Trim()
$rocmFwd = $rocmRoot -replace '\\', '/'
$bitcode = "$rocmFwd/lib/llvm/amdgcn/bitcode"
if (-not (Test-Path (Join-Path $rocmRoot "lib\llvm\bin\clang++.exe"))) {
    throw "ROCm clang++ not found under $rocmRoot"
}

# 2. Locate Visual Studio Build Tools (MSVC headers, CRT, linker, CMake, Ninja)
$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
if (-not (Test-Path $vswhere)) { throw "vswhere.exe not found; install Visual Studio with C++ workload." }
$vsPath = (& $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath).Trim()
if (-not $vsPath) { throw "Visual Studio with C++ tools not found." }
$vcvars = Join-Path $vsPath "VC\Auxiliary\Build\vcvars64.bat"

$geoLabel = if ($GeometryFile) { [System.IO.Path]::GetFileNameWithoutExtension($GeometryFile) } else { $Geometry }
$buildDir = Join-Path $RepoRoot "build-$geoLabel-gfx1100"
$stageDir = Join-Path $RepoRoot "dist-hip\$geoLabel"

if ($Clean -and (Test-Path $buildDir)) {
    Write-Host "Cleaning $buildDir ..." -ForegroundColor Yellow
    Remove-Item -Recurse -Force $buildDir
}

$portableVal = if ($Portable) { "ON" } else { "OFF" }
$testsVal = if ($Tests) { "ON" } else { "OFF" }

$geoArgs = if ($GeometryFile) {
    "-DSTRATA_GEOMETRY_FILE=`"$($GeometryFile -replace '\\', '/')`""
} else {
    "-DSTRATA_GEOMETRY=$Geometry"
}
$extraStr = ($ExtraCMakeArgs -join " ")

# 3. Run configure + Ninja build inside vcvars64 environment
$cmdScript = @"
@echo off
call "$vcvars" >nul || exit /b 1
set "HIP_PLATFORM=amd"
set "HIP_PATH=$rocmRoot"
set "ROCM_PATH=$rocmRoot"
set "PATH=$rocmRoot\bin;$rocmRoot\lib\llvm\bin;%PATH%"

if not exist "$buildDir\build.ninja" (
  echo [build_gfx1100] Configuring $geoLabel for $Archs [Portable=$portableVal, Tests=$testsVal] ...
  cmake -G Ninja -S "$RepoRoot\engine" -B "$buildDir" -DCMAKE_BUILD_TYPE=Release ^
    -DSTRATA_ENABLE_HIP=ON -DSTRATA_ENABLE_CUDA=OFF ^
    -DSTRATA_BUILD_TESTS=$testsVal -DSTRATA_BUILD_SPLIT=OFF ^
    -DSTRATA_NATIVE_EXPERTS=ON -DSTRATA_PORTABLE=$portableVal ^
    "-DCMAKE_HIP_ARCHITECTURES=$Archs" ^
    "-DCMAKE_C_COMPILER=$rocmFwd/lib/llvm/bin/clang.exe" ^
    "-DCMAKE_CXX_COMPILER=$rocmFwd/lib/llvm/bin/clang++.exe" ^
    "-DCMAKE_HIP_COMPILER=$rocmFwd/lib/llvm/bin/clang++.exe" ^
    "-DCMAKE_HIP_COMPILER_ROCM_ROOT=$rocmFwd" ^
    "-DCMAKE_PREFIX_PATH=$rocmFwd" ^
    "-DCMAKE_HIP_FLAGS=--rocm-path=$rocmFwd --rocm-device-lib-path=$bitcode" ^
    $geoArgs $extraStr || exit /b 1
)

echo [build_gfx1100] Building targets in $buildDir ...
if "$testsVal"=="ON" (
  cmake --build "$buildDir" || exit /b 1
) else (
  cmake --build "$buildDir" --target strata strata-device || exit /b 1
)
"@

$tmpBat = Join-Path $env:TEMP "strata_build_${geoLabel}_gfx1100.bat"
Set-Content -Path $tmpBat -Value $cmdScript -Encoding ASCII
try {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    & cmd.exe /c $tmpBat
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    $sw.Stop()
    Write-Host ("Build succeeded in {0:N1}s." -f $sw.Elapsed.TotalSeconds) -ForegroundColor Green
} finally {
    Remove-Item $tmpBat -ErrorAction SilentlyContinue
}

# 4. Stage runnable directory (dist-hip\<geoLabel>\)
if (-not $NoStage) {
    $builtExe = Get-ChildItem $buildDir -Recurse -Filter "strata.exe" | Select-Object -First 1
    $builtDev = Get-ChildItem $buildDir -Recurse -Filter "strata-device.exe" | Select-Object -First 1
    if (-not $builtExe) { throw "strata.exe not found in $buildDir" }

    $needsRuntime = -not (Test-Path (Join-Path $stageDir "amdhip64_7.dll"))
    if ($needsRuntime) {
        Write-Host "Packaging ROCm runtime DLLs into $stageDir (one-time per geometry)..." -ForegroundColor Cyan
        $pkgOut = Join-Path $RepoRoot "dist-hip\_pkg_$geoLabel"
        New-Item -ItemType Directory -Force -Path $pkgOut | Out-Null
        $pkgBat = @"
@echo off
call "$vcvars" >nul || exit /b 1
"$VenvDir\Scripts\python.exe" "$RepoRoot\terminal\tools\hip\package_windows.py" ^
  --build "$buildDir" --rocm "$rocmRoot" --archs "$Archs" ^
  --rocm-version "10.2.0a20260930" --out "$pkgOut" || exit /b 1
"@
        $tmpPkg = Join-Path $env:TEMP "strata_pkg_${geoLabel}.bat"
        Set-Content -Path $tmpPkg -Value $pkgBat -Encoding ASCII
        try {
            & cmd.exe /c $tmpPkg
            if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
        } finally {
            Remove-Item $tmpPkg -ErrorAction SilentlyContinue
        }
        $zipPath = Join-Path $pkgOut "strata-windows-x64-hip.zip"
        if (Test-Path $stageDir) { Remove-Item -Recurse -Force $stageDir }
        Expand-Archive -Path $zipPath -DestinationPath $stageDir -Force
        Remove-Item -Recurse -Force $pkgOut
    } else {
        Write-Host "Updating binaries in existing staged folder $stageDir ..." -ForegroundColor Cyan
        Copy-Item $builtExe.FullName (Join-Path $stageDir "strata.exe") -Force
        if ($builtDev) { Copy-Item $builtDev.FullName (Join-Path $stageDir "strata-device.exe") -Force }
    }

    Write-Host "`nStaged custom engine ready:" -ForegroundColor Green
    Write-Host "  $(Join-Path $stageDir 'strata.exe')"
    & (Join-Path $stageDir "strata.exe") --version
}
