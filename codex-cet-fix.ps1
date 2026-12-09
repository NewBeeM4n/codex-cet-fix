#Requires -Version 5.1
<#
.SYNOPSIS
    Repairs the Codex Desktop / ChatGPT Work startup crash:

        Fatal error. Your Windows doesn't fully support CET.
        Please install all available Windows updates.

    (process exit code -2146233082 / 0x80131506)

.DESCRIPTION
    Codex ships its own PowerShell (pwsh.exe), currently .NET 11 (was .NET 10; both
    are affected). On Windows builds
    whose kernel32.dll does not export QueueUserAPC2, the coreclr refuses
    to start and the whole local command executor dies.

    coreclr only consults kernel32!QueueUserAPC2 when it decides the process
    should use "special user mode APCs" -- see the root cause in README.md.

    This script makes Codex stop using the broken bundled PowerShell, so it falls
    back to a PowerShell that is not affected (PowerShell 7.4 LTS, which runs on
    .NET 8 and has no such check).

    The change is a single file rename and is fully reversible.

.PARAMETER Rollback
    Undo the repair: rename pwsh.exe.disabled-backup back to pwsh.exe.

.PARAMETER IncludePrevious
    Also patch rotated runtime folders (codex-primary-runtime.previous-*).
    By default only the active runtime folder is touched.

.PARAMETER SkipSelfCheck
    Do not run the end-to-end verification through the Codex CLI.

.PARAMETER Force
    Apply the repair even when kernel32!QueueUserAPC2 IS present (i.e. when this
    script's diagnosis says the repair should be unnecessary).

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\codex-cet-fix.ps1

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\codex-cet-fix.ps1 -Rollback

.NOTES
    Idempotent: safe to run repeatedly. Running it again after a Codex update is
    the intended recovery path -- updates re-extract pwsh.exe and the crash
    returns.
#>
[CmdletBinding()]
param(
    [switch]$Rollback,
    [switch]$IncludePrevious,
    [switch]$SkipSelfCheck,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$script:HadProblem = $false

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------

function Write-Head { param([string]$Text) Write-Host ""; Write-Host "== $Text ==" -ForegroundColor Cyan }
function Write-Ok   { param([string]$Text) Write-Host "   [ ok ] $Text" -ForegroundColor Green }
function Write-Note { param([string]$Text) Write-Host "   [info] $Text" -ForegroundColor Gray }
function Write-Warn2{ param([string]$Text) Write-Host "   [warn] $Text" -ForegroundColor Yellow }
function Write-Bad  { param([string]$Text) Write-Host "   [fail] $Text" -ForegroundColor Red; $script:HadProblem = $true }

# Runs an executable with a hard timeout and returns exit code + output.
function Invoke-Probe {
    param(
        [Parameter(Mandatory)][string]$Exe,
        [string]$Arguments = '-NoProfile -Command "Write-Output CODEX_CET_PROBE_OK"',
        [int]$TimeoutMs = 20000
    )

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName               = $Exe
    $psi.Arguments              = $Arguments
    $psi.UseShellExecute        = $false
    $psi.CreateNoWindow         = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true

    try {
        $proc = [System.Diagnostics.Process]::Start($psi)
    } catch {
        return [pscustomobject]@{ Ran = $false; TimedOut = $false; ExitCode = $null; StdOut = ''; StdErr = $_.Exception.Message }
    }

    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()

    if (-not $proc.WaitForExit($TimeoutMs)) {
        try { $proc.Kill() } catch { }
        return [pscustomobject]@{ Ran = $false; TimedOut = $true; ExitCode = $null; StdOut = ''; StdErr = 'timed out' }
    }

    [pscustomobject]@{
        Ran      = $true
        TimedOut = $false
        ExitCode = $proc.ExitCode
        StdOut   = ($outTask.Result).Trim()
        StdErr   = ($errTask.Result).Trim()
    }
}

function Get-CodexRuntimeRoots {
    param([switch]$IncludingPrevious)

    $cache = Join-Path $env:USERPROFILE '.cache\codex-runtimes'
    if (-not (Test-Path -LiteralPath $cache)) { return @() }

    $dirs = Get-ChildItem -LiteralPath $cache -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like 'codex-primary-runtime*' }

    if ($IncludingPrevious) { return @($dirs) }

    $active = $dirs | Where-Object { $_.Name -eq 'codex-primary-runtime' }
    if ($active) { return @($active) }

    # Fallback: nothing named exactly as the active folder -- use the newest.
    return @($dirs | Sort-Object LastWriteTime -Descending | Select-Object -First 1)
}

function Get-BundledPwshPath {
    param([Parameter(Mandatory)][string]$RuntimeRoot)
    Join-Path $RuntimeRoot 'dependencies\native\powershell\pwsh.exe'
}

function Get-BundledPwshDisabledPath {
    param([Parameter(Mandatory)][string]$RuntimeRoot)
    Join-Path $RuntimeRoot 'dependencies\native\powershell\pwsh.exe.disabled-backup'
}

function Test-KernelHasQueueUserApc2 {
    $sys = Join-Path $env:SystemRoot 'System32\kernel32.dll'
    if (-not (Test-Path -LiteralPath $sys)) { return $null }
    $bytes = [System.IO.File]::ReadAllBytes($sys)
    $ascii = [System.Text.Encoding]::ASCII.GetString($bytes)
    return ($ascii -match 'QueueUserAPC2')
}

function Get-CodexCli {
    $roots = @(
        (Join-Path $env:LOCALAPPDATA 'OpenAI\Codex\bin'),
        (Join-Path $env:USERPROFILE  '.codex\.sandbox-bin')
    )
    $found = @()
    foreach ($root in $roots) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        $found += Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue |
                  ForEach-Object { Join-Path $_.FullName 'codex.exe' } |
                  Where-Object { Test-Path -LiteralPath $_ }
    }
    if (-not $found) { return $null }
    return ($found | Sort-Object { (Get-Item -LiteralPath $_).LastWriteTime } -Descending | Select-Object -First 1)
}

function Get-PreferredShell {
    $candidates = @(
        (Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'PowerShell\7\pwsh.exe'),
        (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe')
    )
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c)) { return $c }
    }
    return $null
}

# ---------------------------------------------------------------------------
# rollback
# ---------------------------------------------------------------------------

if ($Rollback) {
    Write-Head 'Rollback: restoring bundled pwsh.exe'
    $roots = Get-CodexRuntimeRoots -IncludingPrevious
    if (-not $roots) { Write-Warn2 'No codex runtime folders found.'; exit 0 }

    $restored = 0
    foreach ($root in $roots) {
        $exe      = Get-BundledPwshPath         -RuntimeRoot $root.FullName
        $disabled = Get-BundledPwshDisabledPath -RuntimeRoot $root.FullName

        if ((Test-Path -LiteralPath $disabled) -and -not (Test-Path -LiteralPath $exe)) {
            Move-Item -LiteralPath $disabled -Destination $exe -Force
            Write-Ok "Restored: $exe"
            $restored++
        } elseif (Test-Path -LiteralPath $exe) {
            Write-Note "Already present, nothing to restore: $exe"
        } else {
            Write-Note "Neither file present: $($root.FullName)"
        }
    }

    Write-Host ""
    if ($restored -gt 0) {
        Write-Warn2 'Rollback complete. The CET crash will return on this machine.'
    } else {
        Write-Note 'Nothing was restored.'
    }
    exit 0
}

# ---------------------------------------------------------------------------
# 0. preflight -- is this actually the CET problem?
# ---------------------------------------------------------------------------

Write-Head 'Preflight: does this machine have the missing OS API?'

$hasApc2 = Test-KernelHasQueueUserApc2

if ($hasApc2 -eq $true) {
    Write-Ok 'kernel32.dll exports QueueUserAPC2.'
    Write-Note 'The coreclr CET check should pass here, so this script is'
    Write-Note 'probably not the fix for your error. Run codex-cet-diagnose.ps1 and'
    Write-Note 'open an issue with its output.'
    if (-not $Force) { exit 0 }
    Write-Warn2 '-Force given: continuing anyway.'
} elseif ($hasApc2 -eq $false) {
    # Expected on an affected machine -- this confirms the diagnosis, it is not a failure.
    Write-Host "   [yes ] kernel32.dll does NOT export QueueUserAPC2. This is the crash condition." -ForegroundColor Green
} else {
    Write-Warn2 'Could not read kernel32.dll; continuing on the assumption it is affected.'
}

# ---------------------------------------------------------------------------
# 1. disable the bundled PowerShell
# ---------------------------------------------------------------------------

Write-Head 'Step 1/3: stop Codex from using its bundled PowerShell'

$roots = Get-CodexRuntimeRoots -IncludingPrevious:$IncludePrevious
if (-not $roots) {
    Write-Warn2 'No codex runtime folder found under:'
    Write-Note (Join-Path $env:USERPROFILE '.cache\codex-runtimes')
    Write-Note 'Launch Codex Desktop once so it materialises its runtime, then re-run.'
    exit 1
}

$changed = 0
foreach ($root in $roots) {
    $exe      = Get-BundledPwshPath         -RuntimeRoot $root.FullName
    $disabled = Get-BundledPwshDisabledPath -RuntimeRoot $root.FullName

    if (Test-Path -LiteralPath $exe) {
        if (Test-Path -LiteralPath $disabled) { Remove-Item -LiteralPath $disabled -Force }
        Move-Item -LiteralPath $exe -Destination $disabled -Force
        Write-Ok "Disabled: $exe"
        $changed++
    } elseif (Test-Path -LiteralPath $disabled) {
        Write-Ok "Already disabled: $($root.FullName)"
    } else {
        Write-Note "No pwsh.exe in: $($root.FullName)"
    }
}

# ---------------------------------------------------------------------------
# 2. confirm a usable replacement shell exists
# ---------------------------------------------------------------------------

Write-Head 'Step 2/3: confirm a usable replacement shell'

$shell = Get-PreferredShell
if (-not $shell) {
    Write-Bad 'No replacement PowerShell found.'
    Write-Note 'Install PowerShell 7.4 LTS (recommended, .NET 8 based):'
    Write-Note '    winget install --id Microsoft.PowerShell --version 7.4.22.0'
    exit 1
}

$probe = Invoke-Probe -Exe $shell -Arguments '-NoProfile -Command "Write-Output CODEX_CET_PROBE_OK"'
if ($probe.Ran -and $probe.StdOut -match 'CODEX_CET_PROBE_OK') {
    Write-Ok "Working replacement shell: $shell"
} else {
    Write-Bad "Replacement shell did not run cleanly: $shell"
    if ($probe.StdErr) { Write-Note $probe.StdErr }
    exit 1
}

# ---------------------------------------------------------------------------
# 3. end-to-end verification through the Codex CLI
# ---------------------------------------------------------------------------

Write-Head 'Step 3/3: verify Codex can execute a command'

if ($SkipSelfCheck) {
    Write-Note 'Skipped (-SkipSelfCheck).'
} else {
    $codex = Get-CodexCli
    if (-not $codex) {
        Write-Warn2 'Codex CLI not found; cannot self-check.'
        Write-Note 'Verify manually: ask Codex to run  Write-Output "CET_TEST_OK"'
    } else {
        Write-Note "Using: $codex"
        $tmp = Join-Path $env:TEMP ("codex-cet-fix-check-" + [guid]::NewGuid().ToString('N') + ".txt")
        $prompt = 'Use your shell tool to run exactly: Write-Output "CET_TEST_OK"'

        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            & $codex exec --skip-git-repo-check -C $env:USERPROFILE $prompt *> $tmp
        } catch {
            Write-Note "self-check invocation raised: $($_.Exception.Message)"
        } finally {
            $ErrorActionPreference = $prev
        }

        $text = if (Test-Path -LiteralPath $tmp) { Get-Content -LiteralPath $tmp -Raw } else { '' }
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue

        if ($text -match 'CET_TEST_OK') {
            Write-Ok 'Self-check passed: Codex executed the command successfully.'
        } else {
            Write-Warn2 'Could not confirm success. Raw output follows:'
            Write-Host $text
            $script:HadProblem = $true
        }
    }
}

# ---------------------------------------------------------------------------
# summary
# ---------------------------------------------------------------------------

Write-Head 'Summary'
if ($changed -gt 0) { Write-Ok "$changed bundled PowerShell file(s) disabled." }
else                { Write-Note 'Nothing to change (already repaired).' }

Write-Host ""
Write-Note 'Rollback at any time:   .\codex-cet-fix.ps1 -Rollback'
Write-Note 'Re-run after every Codex update -- updates restore the broken file.'

if ($script:HadProblem) { exit 1 } else { exit 0 }
