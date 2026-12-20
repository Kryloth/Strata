<#
.SYNOPSIS
  Safely sync local main with upstream/main and rebase the current fork branch on top.
#>
[CmdletBinding()]
param(
    [string]$UpstreamBranch = "main",
    [string]$ForkBranch = ""
)

$ErrorActionPreference = "Stop"
$RepoRoot = Split-Path -Parent $PSScriptRoot
Push-Location $RepoRoot
try {
    $status = git status --porcelain
    if ($status) {
        Write-Error "Working tree is not clean. Commit or stash changes before syncing."
        exit 1
    }

    $current = (git rev-parse --abbrev-ref HEAD).Trim()
    if (-not $ForkBranch) {
        $ForkBranch = if ($current -ne $UpstreamBranch) { $current } else { "gfx1100-opt" }
    }

    Write-Host "Fetching upstream/$UpstreamBranch..." -ForegroundColor Cyan
    git fetch upstream $UpstreamBranch
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

    Write-Host "Fast-forwarding local $UpstreamBranch to upstream/$UpstreamBranch..." -ForegroundColor Cyan
    git checkout $UpstreamBranch
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    git merge --ff-only "upstream/$UpstreamBranch"
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

    if ($ForkBranch -and (git branch --list $ForkBranch)) {
        Write-Host "Rebasing $ForkBranch onto $UpstreamBranch..." -ForegroundColor Cyan
        git checkout $ForkBranch
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
        git rebase $UpstreamBranch
        if ($LASTEXITCODE -ne 0) {
            Write-Warning "Rebase paused due to conflicts. Resolve them, then run: git rebase --continue"
            exit $LASTEXITCODE
        }
    }

    Write-Host "`nSync complete. Current HEAD:" -ForegroundColor Green
    git log -n 5 --oneline
    Write-Host "`nTo update your GitHub fork when ready:" -ForegroundColor Yellow
    Write-Host "  git push origin $UpstreamBranch"
    Write-Host "  git push --force-with-lease origin $ForkBranch"
} finally {
    Pop-Location
}
