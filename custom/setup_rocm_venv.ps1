<#
.SYNOPSIS
  Idempotently creates D:\LLM\Strata\.rocm-win with AMD TheRock ROCm wheels for gfx1100.
#>
[CmdletBinding()]
param(
    [string]$Archs = "gfx1100",
    [string]$RocmVersion = "10.2.0a20260930",
    [string]$RocmIndex = "https://nightly.repo.amd.com/rocm/whl-next/",
    [switch]$Force
)

$ErrorActionPreference = "Stop"
$RepoRoot = Split-Path -Parent $PSScriptRoot
$VenvDir = Join-Path $RepoRoot ".rocm-win"
$StampFile = Join-Path $VenvDir "strata-rocm.txt"

$archList = $Archs -split ';' | Where-Object { $_ -and $_.Trim() -ne "" }
$extras = "libraries,devel," + (($archList | ForEach-Object { "device-$($_.Trim())" }) -join ",")
$want = "$RocmVersion $extras"

if (-not $Force -and (Test-Path $StampFile)) {
    $have = (Get-Content $StampFile -Raw).Trim()
    if ($have -eq $want -and (Test-Path (Join-Path $VenvDir "Scripts\rocm-sdk.exe"))) {
        $root = & (Join-Path $VenvDir "Scripts\rocm-sdk.exe") path --root
        if ($LASTEXITCODE -eq 0 -and (Test-Path (Join-Path $root "lib\llvm\bin\clang++.exe"))) {
            Write-Host "ROCm venv already ready: $root ($want)" -ForegroundColor Green
            return
        }
    }
}

$uv = Get-Command uv -ErrorAction SilentlyContinue
if (-not (Test-Path (Join-Path $VenvDir "Scripts\python.exe"))) {
    Write-Host "Creating isolated Python venv at $VenvDir ..." -ForegroundColor Cyan
    if ($uv) {
        & $uv.Source venv --seed $VenvDir
    } else {
        python -m venv $VenvDir
    }
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}

$pkgSpec = "rocm[$extras]==$RocmVersion"
Write-Host "Installing $pkgSpec from $RocmIndex ..." -ForegroundColor Cyan
if ($uv) {
    & $uv.Source pip install --python (Join-Path $VenvDir "Scripts\python.exe") --index-url $RocmIndex $pkgSpec
} else {
    & (Join-Path $VenvDir "Scripts\python.exe") -m pip install --disable-pip-version-check --index-url $RocmIndex $pkgSpec
}
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

Write-Host "Initializing rocm-sdk..." -ForegroundColor Cyan
& (Join-Path $VenvDir "Scripts\rocm-sdk.exe") init
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

Set-Content -Path $StampFile -Value $want -Encoding ASCII
$rocmRoot = (& (Join-Path $VenvDir "Scripts\rocm-sdk.exe") path --root).Trim()
Write-Host "ROCm SDK ready at: $rocmRoot" -ForegroundColor Green
