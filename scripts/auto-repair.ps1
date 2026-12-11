#Requires -Version 5.1
<#
.SYNOPSIS
    Silent background repair invoked by the watchdog. Prints nothing, logs one
    line to a rolling log, and never calls the network.

.DESCRIPTION
    Called by %LOCALAPPDATA%\codex-cet-fix\run-fix.vbs. Does the same work as
    codex-cet-shim.ps1 -SkipSelfCheck, but is quiet about it: the watchdog runs
    every 2 minutes and must not pop windows or spam output.

    Exits 0 whether or not a repair was needed.
#>
[CmdletBinding()]
param([string]$SourceDir = (Join-Path $env:ProgramFiles 'PowerShell\7'))

$ErrorActionPreference = 'Stop'

$runtimeRoot = Join-Path $env:USERPROFILE '.cache\codex-runtimes\codex-primary-runtime'
$psDir       = Join-Path $runtimeRoot 'dependencies\native\powershell'
$bundledExe  = Join-Path $psDir 'pwsh.exe'
$rcPath      = Join-Path $psDir 'pwsh.runtimeconfig.json'
$sourceExe   = Join-Path $SourceDir 'pwsh.exe'

$logDir = Join-Path $env:LOCALAPPDATA 'codex-cet-fix'
$logOut = Join-Path $logDir 'watchdog.log'

function Write-Log {
    param([string]$Text)
    try {
        New-Item -ItemType Directory -Force -Path $logDir | Out-Null
        if ((Test-Path -LiteralPath $logOut) -and (Get-Item -LiteralPath $logOut).Length -gt 512KB) {
            Move-Item -LiteralPath $logOut -Destination ($logOut + '.1') -Force
        }
        Add-Content -LiteralPath $logOut -Value ("{0}  {1}" -f (Get-Date).ToString('s'), $Text)
    } catch { }
}

# ---------------------------------------------------------------------------
# Decide whether anything needs doing.
# ---------------------------------------------------------------------------

if (-not (Test-Path -LiteralPath $psDir)) { Write-Log 'skip: runtime folder absent'; exit 0 }

$needsFix = $false
if (Test-Path -LiteralPath $rcPath) {
    $rc = Get-Content -LiteralPath $rcPath -Raw
    if ($rc -match 'net10\.0' -or $rc -match 'net11\.0') { $needsFix = $true }
} else {
    $needsFix = $true
}

if (-not $needsFix) { exit 0 }

Write-Log 'broken bundled PowerShell detected, repairing'

if (-not (Test-Path -LiteralPath $sourceExe)) {
    Write-Log "FAIL: no PowerShell 7.4 LTS at $sourceExe"
    exit 1
}

try {
    # Preserve the broken original once, then overwrite the path with the .NET 8 build.
    $origExe = Join-Path $psDir 'pwsh.exe.cet-broken-original'
    if ((Test-Path -LiteralPath $bundledExe) -and -not (Test-Path -LiteralPath $origExe)) {
        Move-Item -LiteralPath $bundledExe -Destination $origExe -Force
    }

    Get-ChildItem -LiteralPath $SourceDir -Filter '*' | ForEach-Object {
        if ($_.Name -eq 'pwsh.exe') { return }
        Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $psDir $_.Name) -Recurse -Force
    }
    Copy-Item -LiteralPath $sourceExe -Destination $bundledExe -Force

    $ver = & $bundledExe -NoProfile -Command '$PSVersionTable.PSVersion.ToString()' 2>&1
    Write-Log ("repaired: bundled path now runs " + (($ver -join ' ').Trim()))
} catch {
    Write-Log ("FAIL: " + $_.Exception.Message)
    exit 1
}

exit 0
