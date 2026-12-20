# Kryloth's Custom Strata Fork (`gfx1100` / RX 7900 GRE)

This directory holds all custom build, upstream-sync, and benchmark tooling for this fork. Keeping it isolated under `custom/` (and putting custom HIP kernels in dedicated files under `engine/src/kernels/gfx1100_custom/`) keeps rebases onto upstream `Niko1221/Strata` fast and conflict-free.

## Git Layout

- `origin` — `https://github.com/Kryloth/Strata.git` (this fork)
- `upstream` — `https://github.com/Niko1221/Strata.git` (fetch-only; push disabled via `no_push`)
- `main` — clean mirror of `upstream/main` (**do not commit fork changes here**)
- `gfx1100-opt` — active fork branch carrying our `gfx1100` optimizations and tooling

## Common Workflows

### 1. Sync with upstream Strata updates
```powershell
.\custom\sync_upstream.ps1
```
Fetches `upstream/main`, fast-forwards local `main`, and rebases `gfx1100-opt` on top.

### 2. Build `strata.exe` for RX 7900 GRE (`gfx1100`)
```powershell
# Default: Qwen4-35B-A3B (q4_lite geometry)
.\custom\build_gfx1100.ps1

# Build another built-in model geometry (flash_next, q4_mid, q4_big, q4_deep, ...)
.\custom\build_gfx1100.ps1 -Geometry flash_next

# Build a brand-new model geometry header outside the tree
.\custom\build_gfx1100.ps1 -GeometryFile path\to\new_model.hpp

# Also build HIP kernel oracle unit tests
.\custom\build_gfx1100.ps1 -Tests
```
Build outputs live in gitignored folders:
- `.rocm-win\` — isolated ROCm TheRock SDK venv (`gfx1100` only)
- `build-<geometry>-gfx1100\` — incremental Ninja build tree
- `dist-hip\<geometry>\` — self-contained runnable `strata.exe` + ROCm runtime DLLs

### 3. A/B Benchmark Custom Build vs Official Stock Strata
Stop any running Strata server first, then run:
```powershell
.\.rocm-win\Scripts\python.exe .\custom\bench_vs_stock.py
```
Compares decode tok/s, prompt tok/s, VRAM margin, expert hit rate, and output parity between `dist-hip\q4_lite\strata.exe` and the official installed Strata engine.

## Fork Design Rules

1. **Isolate new code:** Place custom kernels and KV storage codecs in dedicated files (e.g. `engine/src/kernels/gfx1100_custom/`) and touch upstream files only with small, guarded `#ifdef` / runtime dispatch hooks.
2. **Keep every optimization opt-in or verifiable:** Always check numerical parity against the FP64 oracle or stock baseline before keeping a change.
3. **Never overwrite official Strata:** Custom binaries run out of `dist-hip\<geometry>\` so reverting to official Strata is always a one-line config change.
