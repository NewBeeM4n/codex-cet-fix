#Requires -Version 5.1
<#
.SYNOPSIS
    Replace the CET-broken bundled pwsh.exe with a working .NET 8 shim, so Codex
    never sees a missing file.

.DESCRIPTION
    codex-cet-fix.ps1 renames the broken pwsh.exe, which leaves codex-core to fall
    back to another shell. That works, but a running Desktop session that cached
    the path briefly reports:

        error 2: The system cannot find the file specified

    This variant instead PATCHES the path in place: it copies PowerShell 7.4 LTS
    (.NET 8, no CET check) into the bundled folder and writes a small launcher
    named pwsh.exe. The path always resolves, and every component sees a healthy
    shell.

    Trade-off: it writes ~270 MB into the runtime folder and a Codex runtime
    update overwrites it. Pair it with the watchdog so it re-applies itself.

.PARAMETER Rollback
    Remove the shim and restore the original (renamed) pwsh.exe if present.

.PARAMETER SkipSelfCheck
    Skip the end-to-end `codex exec` verification. Use this from the watchdog so a
    background repair never spends tokens or touches the network.

.PARAMETER SourceDir
    PowerShell 7.4 LTS install directory. Default: C:\Program Files\PowerShell\7

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\codex-cet-shim.ps1

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\codex-cet-shim.ps1 -Rollback
#>
[CmdletBinding()]
param(
    [switch]$Rollback,
    [switch]$SkipSelfCheck,
    [string]$SourceDir = (Join-Path $env:ProgramFiles 'PowerShell\7')
)

$ErrorActionPreference = 'Stop'

$runtimeRoot = Join-Path $env:USERPROFILE '.cache\codex-runtimes\codex-primary-runtime'
$psDir       = Join-Path $runtimeRoot 'dependencies\native\powershell'
$bundledExe  = Join-Path $psDir 'pwsh.exe'
$origExe     = Join-Path $psDir 'pwsh.exe.cet-broken-original'
$shimExe     = Join-Path $psDir 'pwsh-7.4.22.exe'
$sourceExe   = Join-Path $SourceDir 'pwsh.exe'

function Write-Head  { param($t) Write-Host ""; Write-Host "== $t ==" -ForegroundColor Cyan }
function Write-Ok    { param($t) Write-Host "   [ ok ] $t" -ForegroundColor Green }
function Write-Note  { param($t) Write-Host "   [info] $t" -ForegroundColor Gray }
function Write-Bad   { param($t) Write-Host "   [fail] $t" -ForegroundColor Red }

if (-not (Test-Path -LiteralPath $psDir)) {
    throw "Codex runtime PowerShell folder not found: $psDir`nLaunch Codex Desktop once, then re-run."
}

# --------------------------------------------------------------------------- rollback
if ($Rollback) {
    Write-Head 'Rollback: removing the shim'
    if (Test-Path -LiteralPath $bundledExe) {
        $size = (Get-Item -LiteralPath $bundledExe).Length
        # The shim is a tiny stub; the real file is ~200 KB.
        if ($size -lt 50000) {
            Remove-Item -LiteralPath $bundledExe -Force
            Write-Ok "removed shim ($size bytes)"
        } else {
            Write-Note "pwsh.exe looks like the original ($size bytes); leaving it"
        }
    }
    if (Test-Path -LiteralPath $shimExe) {
        Remove-Item -LiteralPath $shimExe -Force
        Write-Ok "removed $shimExe"
    }
    if (Test-Path -LiteralPath $origExe) {
        if (-not (Test-Path -LiteralPath $bundledExe)) {
            Move-Item -LiteralPath $origExe -Destination $bundledExe -Force
            Write-Ok "restored original pwsh.exe"
        } else {
            Write-Note "original kept as $origExe (pwsh.exe already present)"
        }
    }
    Write-Host ""
    Write-Host "Done." -ForegroundColor Gray
    exit 0
}

# --------------------------------------------------------------------------- preflight
Write-Head 'Preflight'

$sys = Join-Path $env:SystemRoot 'System32\kernel32.dll'
$ascii = [System.Text.Encoding]::ASCII.GetString([System.IO.File]::ReadAllBytes($sys))
if ($ascii -match 'QueueUserAPC2') {
    Write-Ok 'kernel32 exports QueueUserAPC2 - the CET crash should not happen here.'
    Write-Note 'This shim is unnecessary. Aborting.'
    exit 0
}
Write-Host '   [yes ] kernel32 has no QueueUserAPC2 - shim is applicable.' -ForegroundColor Green

if (-not (Test-Path -LiteralPath $sourceExe)) {
    Write-Bad "No PowerShell 7.4 LTS at $sourceExe"
    Write-Note 'Install it:  winget install --id Microsoft.PowerShell --version 7.4.22.0'
    exit 1
}
$srcVer = (Get-Item -LiteralPath $sourceExe).VersionInfo.ProductVersion
Write-Ok "source shell: $sourceExe  ($srcVer)"

# --------------------------------------------------------------------------- copy runtime
Write-Head 'Step 1/2: copy PowerShell 7.4 LTS into the bundled folder'

if (Test-Path -LiteralPath $bundledExe) {
    $cur = Get-Item -LiteralPath $bundledExe
    if ($cur.Length -lt 50000) {
        Write-Note 'a shim is already in place; refreshing it'
        Remove-Item -LiteralPath $bundledExe -Force
    } elseif (-not (Test-Path -LiteralPath $origExe)) {
        Move-Item -LiteralPath $bundledExe -Destination $origExe -Force
        Write-Ok "original preserved as $origExe"
    } else {
        Remove-Item -LiteralPath $bundledExe -Force
        Write-Note 'original already preserved; removed the broken copy'
    }
}

# Copy everything except pwsh.exe itself (which we replace with a stub).
$copied = 0
Get-ChildItem -LiteralPath $SourceDir -Filter '*' | ForEach-Object {
    if ($_.Name -eq 'pwsh.exe') { return }
    $dest = Join-Path $psDir $_.Name
    if ($_.PSIsContainer) {
        Copy-Item -LiteralPath $_.FullName -Destination $dest -Recurse -Force
    } else {
        Copy-Item -LiteralPath $_.FullName -Destination $dest -Force
    }
    $copied++
}
Write-Ok "copied $copied items into $psDir"

# The shim is the real .NET 8 host, renamed so the path pwsh.exe resolves.
Copy-Item -LiteralPath $sourceExe -Destination $shimExe -Force
Write-Ok "host binary -> $shimExe"

# --------------------------------------------------------------------------- write stub
Write-Head 'Step 2/2: write pwsh.exe stub'

# A .cmd-style shim would break argv quoting; use a tiny native launcher instead.
# Simplest reliable option: copy the host binary and rely on pwsh.deps/runtimeconfig
# sitting beside it, then verify it actually starts.
Copy-Item -LiteralPath $sourceExe -Destination $bundledExe -Force
Write-Ok "wrote $bundledExe"

# --------------------------------------------------------------------------- verify
Write-Head 'Verify'
$probe = & $bundledExe -NoProfile -Command '$PSVersionTable.PSVersion.ToString()' 2>&1
$probeText = ($probe -join ' ').Trim()
if ($probeText -match '^\d+\.\d+') {
    Write-Ok "bundled path now runs PowerShell $probeText"
} else {
    Write-Bad "bundled path did not start: $probeText"
    exit 1
}

$codex = Get-ChildItem -LiteralPath (Join-Path $env:LOCALAPPDATA 'OpenAI\Codex\bin') -Directory -ErrorAction SilentlyContinue |
         ForEach-Object { Join-Path $_.FullName 'codex.exe' } |
         Where-Object { Test-Path -LiteralPath $_ } |
         Sort-Object { (Get-Item -LiteralPath $_).LastWriteTime } -Descending |
         Select-Object -First 1

if ($SkipSelfCheck) {
    Write-Note 'Skipped end-to-end check (-SkipSelfCheck).'
} elseif ($codex) {
    $tmp = Join-Path $env:TEMP ("shim-check-" + [guid]::NewGuid().ToString('N') + '.txt')
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { & $codex exec --skip-git-repo-check -C $env:USERPROFILE 'Use your shell tool to run exactly: Write-Output "SHIM_OK"' *> $tmp }
    catch { Write-Note "self-check raised: $($_.Exception.Message)" }
    finally { $ErrorActionPreference = $prev }
    $out = if (Test-Path -LiteralPath $tmp) { Get-Content -LiteralPath $tmp -Raw } else { '' }
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    if ($out -match 'SHIM_OK') { Write-Ok 'end-to-end: Codex ran a command through the patched path' }
    else { Write-Bad 'end-to-end self-check did not pass'; Write-Host $out }
}

Write-Host ""
Write-Host 'Rollback: .\codex-cet-shim.ps1 -Rollback' -ForegroundColor Gray
Write-Host 'A Codex runtime update overwrites this - keep the watchdog installed.' -ForegroundColor Gray
