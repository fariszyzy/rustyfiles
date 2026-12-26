# Updates a custom RustyFiles build from upstream and your fork:
#   1. Verifies the working tree is clean and both origin and upstream remotes exist
#   2. Fetches upstream, fast-forwards main, rebases custom on main (aborts cleanly on conflict)
#   3. Pushes main and custom (--force-with-lease) to origin
#   4. Builds and installs via scripts\install.ps1 -Desktop -Default (unless -SkipInstall)
#   5. Refreshes Open/Save dialog registration if already enabled, then relaunches RustyFiles
param(
    [string]$RepoRoot = (Split-Path $PSScriptRoot -Parent),
    [switch]$DryRun,
    [switch]$SkipInstall,
    [switch]$NoPause
)

$ErrorActionPreference = "Continue"

function Wait-BeforeExit {
    param([string]$Message = "Press Enter to close this window")
    if (-not $NoPause) {
        try {
            Read-Host $Message | Out-Null
        } catch {
            # Ignore when stdin is not interactive
        }
    }
}

function Fail-AndExit {
    param(
        [string]$Message,
        [int]$Code = 1
    )
    Write-Host ""
    Write-Host "ERROR: $Message" -ForegroundColor Red
    Wait-BeforeExit
    exit $Code
}

function Get-ResolvedGitDir {
    param([string]$Root)
    $raw = (& git -C $Root rev-parse --git-dir 2>$null)
    if ($LASTEXITCODE -ne 0 -or -not $raw) {
        return (Join-Path $Root ".git")
    }
    $dir = ($raw | Select-Object -First 1).Trim()
    if ([System.IO.Path]::IsPathRooted($dir)) {
        return $dir
    }
    return [System.IO.Path]::GetFullPath((Join-Path $Root $dir))
}

function Get-GitOperationInProgress {
    param([string]$Root)
    $gitDir = Get-ResolvedGitDir -Root $Root
    $markers = @(
        @{ Name = "rebase-merge"; Label = "rebase" },
        @{ Name = "rebase-apply"; Label = "rebase/am" },
        @{ Name = "MERGE_HEAD"; Label = "merge" },
        @{ Name = "CHERRY_PICK_HEAD"; Label = "cherry-pick" },
        @{ Name = "REVERT_HEAD"; Label = "revert" },
        @{ Name = "BISECT_LOG"; Label = "bisect" }
    )
    foreach ($m in $markers) {
        if (Test-Path -LiteralPath (Join-Path $gitDir $m.Name)) {
            return $m.Label
        }
    }
    return $null
}

function Write-Utf8NoBom {
    param(
        [string]$Path,
        [string]$Content
    )
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Content, $utf8NoBom)
}

function Start-InstalledRustyFiles {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ExePath,
        [string]$WorkingDirectory = (Split-Path $ExePath -Parent)
    )
    if (-not (Test-Path -LiteralPath $ExePath)) {
        throw "The build installed, but RustyFiles could not be reopened automatically because $ExePath was not found."
    }
    try {
        Start-Process -FilePath $ExePath -WorkingDirectory $WorkingDirectory -ErrorAction Stop | Out-Null
    } catch {
        throw "The build installed, but RustyFiles could not be reopened automatically: $_"
    }
}

function Update-DialogRegistrationIfEnabled {
    param(
        [string]$InstallDir,
        [string]$InstallExe
    )
    $classes = "HKCU:\Software\Classes"
    $clsids = @(
        "{DC1C5A9C-E88A-4dde-A5A1-60F82A20AEF7}",
        "{C0B4E2F3-BA21-4773-8DBA-335EC946EB8B}"
    )
    $dllName = "rustyfiles_dialog.dll"

    $currentPaths = @()
    foreach ($c in $clsids) {
        $keyPath = "$classes\CLSID\$c\InprocServer32"
        $val = (Get-ItemProperty -LiteralPath $keyPath -ErrorAction SilentlyContinue).'(default)'
        if (-not $val -or -not $val.ToLowerInvariant().EndsWith($dllName)) {
            return
        }
        $currentPaths += $val
    }

    $srcDll = Join-Path $InstallDir $dllName
    if (-not (Test-Path -LiteralPath $srcDll)) {
        Write-Warning "Open/Save dialog registration is enabled, but $srcDll was not found. Leaving current registration intact."
        return
    }

    # Match crates/rf-app/src/lib.rs dialog_registration(): keep the registered COM copy at
    # %LOCALAPPDATA%\rustyfiles\dialog\rustyfiles_dialog.dll with AppPackages RX permissions
    # and a rustyfiles-exe.txt sidecar pointing at the newly installed exe.
    try {
        $stableRoot = Join-Path $env:LOCALAPPDATA "rustyfiles\dialog"
        $stableDll = Join-Path $stableRoot $dllName
        $sidecar = Join-Path $stableRoot "rustyfiles-exe.txt"

        New-Item -ItemType Directory -Path $stableRoot -Force -ErrorAction Stop | Out-Null
        & icacls $stableRoot /grant "*S-1-15-2-1:(OI)(CI)(RX)" "*S-1-15-2-2:(OI)(CI)(RX)" | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Write-Warning "icacls failed (exit code $LASTEXITCODE) while granting AppPackages RX permissions on $stableRoot."
        }

        $needsCopy = $true
        if (Test-Path -LiteralPath $stableDll) {
            $srcHash = (Get-FileHash -LiteralPath $srcDll -Algorithm SHA256 -ErrorAction Stop).Hash
            $dstHash = (Get-FileHash -LiteralPath $stableDll -Algorithm SHA256 -ErrorAction Stop).Hash
            if ($srcHash -eq $dstHash) {
                $needsCopy = $false
            }
        }

        if ($needsCopy) {
            $partDll = Join-Path $stableRoot "$dllName.part"
            Copy-Item -LiteralPath $srcDll -Destination $partDll -Force -ErrorAction Stop
            $retiredDir = $null
            $retiredDll = $null
            if (Test-Path -LiteralPath $stableDll) {
                $retiredDir = Join-Path $stableRoot ("old-{0}" -f [DateTime]::Now.Ticks)
                New-Item -ItemType Directory -Path $retiredDir -Force -ErrorAction Stop | Out-Null
                $retiredSidecar = Join-Path $retiredDir "rustyfiles-exe.txt"
                if (Test-Path -LiteralPath $sidecar) {
                    Copy-Item -LiteralPath $sidecar -Destination $retiredSidecar -Force -ErrorAction Stop
                } else {
                    Write-Utf8NoBom -Path $retiredSidecar -Content $InstallExe
                }
                $retiredDll = Join-Path $retiredDir $dllName
                try {
                    Move-Item -LiteralPath $stableDll -Destination $retiredDll -Force -ErrorAction Stop
                } catch {
                    Remove-Item -LiteralPath $partDll -Force -ErrorAction SilentlyContinue
                    Remove-Item -LiteralPath $retiredDir -Recurse -Force -ErrorAction SilentlyContinue
                    throw
                }
            }
            try {
                Move-Item -LiteralPath $partDll -Destination $stableDll -Force -ErrorAction Stop
            } catch {
                Remove-Item -LiteralPath $partDll -Force -ErrorAction SilentlyContinue
                if ($retiredDll -and (Test-Path -LiteralPath $retiredDll)) {
                    Move-Item -LiteralPath $retiredDll -Destination $stableDll -Force -ErrorAction SilentlyContinue
                    Remove-Item -LiteralPath $retiredDir -Recurse -Force -ErrorAction SilentlyContinue
                }
                throw
            }
        }

        $expectedBytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($InstallExe)
        $sidecarCurrent = $false
        if (Test-Path -LiteralPath $sidecar) {
            $actualBytes = [System.IO.File]::ReadAllBytes($sidecar)
            if ($actualBytes.Length -eq $expectedBytes.Length) {
                $sidecarCurrent = $true
                for ($i = 0; $i -lt $actualBytes.Length; $i++) {
                    if ($actualBytes[$i] -ne $expectedBytes[$i]) {
                        $sidecarCurrent = $false
                        break
                    }
                }
            }
        }
        if (-not $sidecarCurrent) {
            Write-Utf8NoBom -Path $sidecar -Content $InstallExe
        }

        $changed = $false
        foreach ($c in $clsids) {
            $keyPath = "$classes\CLSID\$c\InprocServer32"
            $cur = (Get-ItemProperty -LiteralPath $keyPath -ErrorAction SilentlyContinue).'(default)'
            $model = (Get-ItemProperty -LiteralPath $keyPath -ErrorAction SilentlyContinue).ThreadingModel
            if (-not $cur -or -not $cur.Equals($stableDll, [System.StringComparison]::OrdinalIgnoreCase)) {
                Set-ItemProperty -LiteralPath $keyPath -Name "(default)" -Value $stableDll -ErrorAction Stop
                $changed = $true
            }
            if ($model -ne "Apartment") {
                Set-ItemProperty -LiteralPath $keyPath -Name "ThreadingModel" -Value "Apartment" -ErrorAction Stop
                $changed = $true
            }
        }

        if ($changed -or $needsCopy) {
            Write-Host "Refreshed Open/Save dialog registration to $stableDll" -ForegroundColor Green
        } else {
            Write-Host "Open/Save dialog registration is already up to date." -ForegroundColor Gray
        }
    } catch {
        Write-Warning "Could not refresh Open/Save dialog registration (RustyFiles will re-check on startup): $_"
    }
}

Write-Host "=== RustyFiles Custom Updater ===" -ForegroundColor Cyan
Write-Host "Source folder: $RepoRoot"

# 1. Preconditions: repo folder, .git, git CLI
if (-not (Test-Path -LiteralPath $RepoRoot)) {
    Fail-AndExit "The source folder does not exist: $RepoRoot"
}
if (-not (Test-Path -LiteralPath (Join-Path $RepoRoot ".git"))) {
    Fail-AndExit "This folder is not a git repository (missing .git): $RepoRoot"
}
if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    Fail-AndExit "Git is not installed or not on PATH."
}

# 2. Refuse if another Git operation is already in progress
$inProgressOp = Get-GitOperationInProgress -Root $RepoRoot
if ($inProgressOp) {
    Fail-AndExit "A Git $inProgressOp operation is already in progress in $RepoRoot. Finish or abort it yourself first. Nothing was aborted, switched, or pushed, and your installed RustyFiles was NOT touched."
}

# 3. Clean working tree guard (cannot be bypassed by status.showUntrackedFiles=no)
$statusOutput = @(& git -C $RepoRoot status --porcelain --untracked-files=all)
if ($LASTEXITCODE -ne 0) {
    Fail-AndExit "Could not check git status in $RepoRoot. Your installed RustyFiles was NOT touched."
}
if ($statusOutput.Count -gt 0 -and ($statusOutput -join "").Trim().Length -gt 0) {
    Write-Host ""
    Write-Host "Uncommitted files found:" -ForegroundColor Yellow
    $statusOutput | ForEach-Object { Write-Host "  $_" -ForegroundColor Yellow }
    Fail-AndExit "There are unsaved/uncommitted changes in the source folder. Commit or stash them first. Your installed RustyFiles was NOT touched."
}

# 4. Verify remotes origin and upstream exist
foreach ($remote in @("origin", "upstream")) {
    & git -C $RepoRoot remote get-url $remote | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Fail-AndExit "Git remote '$remote' is missing in $RepoRoot. Your installed RustyFiles was NOT touched."
    }
}

# 4. Dry-run summary
if ($DryRun) {
    Write-Host ""
    Write-Host "[DryRun] All preconditions passed (clean working tree; remotes 'origin' and 'upstream' exist)." -ForegroundColor Green
    Write-Host "[DryRun] Planned steps:"
    Write-Host "  1. git -C `"$RepoRoot`" fetch upstream"
    Write-Host "  2. git -C `"$RepoRoot`" checkout main"
    Write-Host "  3. git -C `"$RepoRoot`" merge --ff-only upstream/main"
    Write-Host "  4. git -C `"$RepoRoot`" checkout custom"
    Write-Host "  5. git -C `"$RepoRoot`" rebase main  (aborts cleanly and exits 2 on conflict)"
    Write-Host "  6. git -C `"$RepoRoot`" push origin main"
    Write-Host "  7. git -C `"$RepoRoot`" push origin custom --force-with-lease"
    if (-not $SkipInstall) {
        Write-Host "  8. $(Join-Path $RepoRoot 'scripts\install.ps1') -Desktop -Default"
        Write-Host "  9. Refresh Open/Save dialog registration if already enabled"
        Write-Host " 10. Relaunch $(Join-Path $env:LOCALAPPDATA 'Programs\rustyfiles\rustyfiles.exe')"
    } else {
        Write-Host "  8. [SkipInstall] Build, install, dialog refresh, and relaunch skipped."
    }
    Write-Host ""
    Write-Host "[DryRun] Complete. No files, branches, remotes, or installed apps were changed." -ForegroundColor Cyan
    exit 0
}

# 5. Execute git update sequence
$startingBranchRaw = (& git -C $RepoRoot branch --show-current 2>$null)
$startingBranch = if ($LASTEXITCODE -eq 0 -and $startingBranchRaw) { ($startingBranchRaw | Select-Object -First 1).Trim() } else { $null }
$startedRebase = $false

Write-Host ""
Write-Host "[1/7] Fetching official updates from upstream..." -ForegroundColor Cyan
& git -C $RepoRoot fetch upstream
if ($LASTEXITCODE -ne 0) {
    Fail-AndExit "Could not fetch updates from 'upstream'. Check your internet connection. Your installed RustyFiles was NOT touched."
}

Write-Host "[2/7] Switching to main branch..." -ForegroundColor Cyan
& git -C $RepoRoot checkout main
if ($LASTEXITCODE -ne 0) {
    Fail-AndExit "Could not check out the 'main' branch. Your installed RustyFiles was NOT touched."
}

Write-Host "[3/7] Fast-forwarding main to upstream/main..." -ForegroundColor Cyan
& git -C $RepoRoot merge --ff-only upstream/main
if ($LASTEXITCODE -ne 0) {
    if ($startingBranch) {
        & git -C $RepoRoot checkout $startingBranch | Out-Null
    }
    Fail-AndExit "Your local 'main' branch has diverged from 'upstream/main' and could not fast-forward. Switched back to your previous branch (if possible). Your installed RustyFiles was NOT touched."
}
$mainShaRaw = (& git -C $RepoRoot rev-parse main 2>$null)
$mainShaRc = $LASTEXITCODE
$upstreamMainShaRaw = (& git -C $RepoRoot rev-parse upstream/main 2>$null)
$upstreamMainShaRc = $LASTEXITCODE
$mainSha = if ($mainShaRaw) { ($mainShaRaw | Select-Object -First 1).Trim() } else { "" }
$upstreamMainSha = if ($upstreamMainShaRaw) { ($upstreamMainShaRaw | Select-Object -First 1).Trim() } else { "" }
if ($mainShaRc -ne 0 -or $upstreamMainShaRc -ne 0 -or -not $mainSha -or -not $upstreamMainSha -or $mainSha -ne $upstreamMainSha) {
    if ($startingBranch) {
        & git -C $RepoRoot checkout $startingBranch | Out-Null
    }
    Fail-AndExit "Your local 'main' branch has unexpected local commits and does not match 'upstream/main'. 'main' must stay a clean mirror of 'upstream/main'. Nothing was pushed and your installed RustyFiles was NOT touched."
}

Write-Host "[4/7] Switching to custom branch..." -ForegroundColor Cyan
& git -C $RepoRoot checkout custom
if ($LASTEXITCODE -ne 0) {
    $curBranchRaw = (& git -C $RepoRoot branch --show-current 2>$null)
    $curBranch = if ($LASTEXITCODE -eq 0 -and $curBranchRaw) { ($curBranchRaw | Select-Object -First 1).Trim() } else { "" }
    if ($startingBranch -and $curBranch -ne $startingBranch) {
        & git -C $RepoRoot checkout $startingBranch | Out-Null
    }
    Fail-AndExit "Could not check out the 'custom' branch. Switched back to your previous branch (if possible). Your installed RustyFiles was NOT touched."
}
$customBeforeRaw = (& git -C $RepoRoot rev-parse custom 2>$null)
if ($LASTEXITCODE -ne 0 -or -not $customBeforeRaw) {
    Fail-AndExit "Could not read the current commit of the 'custom' branch. Nothing was pushed and your installed RustyFiles was NOT touched."
}
$customBefore = ($customBeforeRaw | Select-Object -First 1).Trim()

Write-Host "[5/7] Rebasing custom branch onto main..." -ForegroundColor Cyan
$startedRebase = $true
& git -C $RepoRoot rebase main
if ($LASTEXITCODE -ne 0) {
    if ($startedRebase) {
        Write-Host ""
        Write-Host "Rebase hit a conflict. Aborting rebase cleanly..." -ForegroundColor Yellow
        & git -C $RepoRoot rebase --abort
        $abortRc = $LASTEXITCODE
        if ($abortRc -ne 0) {
            Write-Warning "git rebase --abort exited with code $abortRc."
        }
        $gitDir = Get-ResolvedGitDir -Root $RepoRoot
        $rebaseStillActive = (Test-Path -LiteralPath (Join-Path $gitDir "rebase-merge")) -or (Test-Path -LiteralPath (Join-Path $gitDir "rebase-apply"))
        if ($rebaseStillActive) {
            Write-Warning "Git rebase state directory is still present under .git. Check git status before continuing."
        } else {
            $headAfterRaw = (& git -C $RepoRoot rev-parse HEAD 2>$null)
            $headAfterRc = $LASTEXITCODE
            $headAfter = if ($headAfterRaw) { ($headAfterRaw | Select-Object -First 1).Trim() } else { "" }
            $postAbortStatus = @(& git -C $RepoRoot status --porcelain --untracked-files=all)
            $postAbortStatusRc = $LASTEXITCODE
            if ($headAfterRc -ne 0 -or -not $headAfter -or $headAfter -ne $customBefore) {
                Write-Warning "HEAD after abort ($headAfter) does not match pre-rebase commit ($customBefore). Check git status."
            } elseif ($postAbortStatusRc -ne 0 -or ($postAbortStatus.Count -gt 0 -and ($postAbortStatus -join "").Trim().Length -gt 0)) {
                Write-Warning "Working tree is not clean after rebase abort. Check git status."
            } else {
                Write-Host "Rebase aborted cleanly. Restored custom to $customBefore with a clean working tree." -ForegroundColor Green
            }
        }
    }
    Write-Host ""
    Write-Host "CONFLICT: Official RustyFiles changed some of the same lines as your custom build." -ForegroundColor Red
    Write-Host "Your installed RustyFiles app was NOT touched and nothing was pushed." -ForegroundColor Yellow
    Write-Host "Please ask an AI agent to resolve the conflict on the 'custom' branch." -ForegroundColor Yellow
    Wait-BeforeExit
    exit 2
}

Write-Host "[6/7] Pushing updated main branch to origin..." -ForegroundColor Cyan
& git -C $RepoRoot push origin main
if ($LASTEXITCODE -ne 0) {
    Fail-AndExit "Could not push 'main' to 'origin'. Your installed RustyFiles was NOT touched."
}

Write-Host "[7/7] Pushing rebased custom branch to origin..." -ForegroundColor Cyan
& git -C $RepoRoot push origin custom --force-with-lease
if ($LASTEXITCODE -ne 0) {
    Fail-AndExit "Could not push 'custom' to 'origin' with --force-with-lease. Your installed RustyFiles was NOT touched."
}

if ($SkipInstall) {
    Write-Host ""
    Write-Host "Git update finished successfully (install and relaunch skipped)." -ForegroundColor Green
    Wait-BeforeExit
    exit 0
}

# 6. Build, install, refresh Open/Save dialog registration if enabled, and relaunch
$installScript = Join-Path $RepoRoot "scripts\install.ps1"
if (-not (Test-Path -LiteralPath $installScript)) {
    Fail-AndExit "Install script not found: $installScript"
}

Write-Host ""
Write-Host "Building and installing your updated custom RustyFiles..." -ForegroundColor Cyan
try {
    & $installScript -Desktop -Default
    if ($LASTEXITCODE -ne 0) {
        throw "install.ps1 exited with code $LASTEXITCODE"
    }
} catch {
    Fail-AndExit "Build or install failed: $_"
}

$installDir = Join-Path $env:LOCALAPPDATA "Programs\rustyfiles"
$installExe = Join-Path $installDir "rustyfiles.exe"

Update-DialogRegistrationIfEnabled -InstallDir $installDir -InstallExe $installExe

Write-Host "Relaunching RustyFiles..." -ForegroundColor Cyan
try {
    Start-InstalledRustyFiles -ExePath $installExe -WorkingDirectory $installDir
} catch {
    Fail-AndExit "$_"
}

Write-Host ""
Write-Host "Done! Your custom RustyFiles has been updated, installed, and relaunched." -ForegroundColor Green
Wait-BeforeExit
exit 0
