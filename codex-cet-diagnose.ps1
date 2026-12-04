#Requires -Version 5.1
<#
.SYNOPSIS
    Read-only diagnostic for the Codex Desktop / ChatGPT Work CET crash:

        Fatal error. Your Windows doesn't fully support CET.
        Please install all available Windows updates.

    (exit code -2146233082 / 0x80131506)

.DESCRIPTION
    Collects the evidence needed to confirm this diagnosis before you change
    anything. Changes nothing. Safe to run and safe to paste into an issue --
    it reports OS and file versions only, never credentials or config contents.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\codex-cet-diagnose.ps1

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\codex-cet-diagnose.ps1 -Save report.txt
#>
[CmdletBinding()]
param(
    [string]$Save = ''
)

$ErrorActionPreference = 'Continue'
$lines = New-Object System.Collections.Generic.List[string]

function Add-Line {
    param([string]$Text = '')
    $lines.Add($Text)
    Write-Host $Text
}

function Add-Section { param([string]$Title) Add-Line ''; Add-Line "== $Title ==" }

# ---------------------------------------------------------------------------

Add-Line 'Codex CET-compat diagnostic (read-only)'
Add-Line ("Run at: " + (Get-Date).ToString('u'))

Add-Section 'Windows'
$cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue
Add-Line ("ProductName    : " + $cv.ProductName)
Add-Line ("DisplayVersion : " + $cv.DisplayVersion)
Add-Line ("Build          : " + $cv.CurrentBuild + '.' + $cv.UBR)
Add-Line ("UBR            : " + $cv.UBR + "   (fix threshold for this bug: >= 5007 on 19041/19045)")

Add-Section 'System DLL versions (the fix lives here)'
foreach ($dll in 'kernel32.dll', 'ntdll.dll') {
    $p = Join-Path $env:SystemRoot "System32\$dll"
    if (Test-Path -LiteralPath $p) {
        Add-Line ("{0,-14} : {1}" -f $dll, (Get-Item $p).VersionInfo.FileVersion)
    } else {
        Add-Line ("{0,-14} : MISSING" -f $dll)
    }
}

Add-Section 'The decisive check: does kernel32 export QueueUserAPC2?'
$sys = Join-Path $env:SystemRoot 'System32\kernel32.dll'
if (Test-Path -LiteralPath $sys) {
    $bytes = [System.IO.File]::ReadAllBytes($sys)
    $ascii = [System.Text.Encoding]::ASCII.GetString($bytes)
    if ($ascii -match 'QueueUserAPC2') {
        Add-Line 'QueueUserAPC2 : PRESENT -> the .NET 10 CET check should pass here.'
        Add-Line '                 If you still crash, this is a different problem.'
    } else {
        Add-Line 'QueueUserAPC2 : MISSING -> this is the crash condition.'
        Add-Line '                 .NET 10 coreclr cannot start; the bundled PowerShell'
        Add-Line '                 and the whole Codex command executor fail.'
    }
    Add-Line ("QueueUserAPC (v1): " + $(if ($ascii -match 'QueueUserAPC') { 'present' } else { 'missing' }))
} else {
    Add-Line 'kernel32.dll  : could not be read'
}

Add-Section 'CET is actually enabled? (usually NOT the trigger)'
$shadowStack = 'could not query'
try {
    $mit = Get-ProcessMitigation -System -ErrorAction Stop
    $ss  = $mit.UserShadowStack
    if ($null -ne $ss) {
        # Property name differs across Windows builds; cope with both.
        $val = $null
        foreach ($prop in 'Enable', 'EnableUserShadowStack', 'UserShadowStackEnable') {
            if ($ss.PSObject.Properties.Name -contains $prop) { $val = $ss.$prop; break }
        }
        if ($null -ne $val) { $shadowStack = "$val" } else { $shadowStack = 'exposed (value not read)' }
    } else {
        $shadowStack = 'no CET mitigation exposed'
    }
} catch {
    $shadowStack = 'Get-ProcessMitigation unavailable'
}
Add-Line ("UserShadowStack (system) : " + $shadowStack)
Add-Line 'NOTE: on affected machines CET is normally NOT enabled. The crash is a'
Add-Line '      MISSING OS API, not a mitigation switch. Do not "fix" it by turning'
Add-Line '      CET off -- that is neither necessary nor sufficient.'

Add-Section 'Codex runtime + bundled PowerShell'
$cache = Join-Path $env:USERPROFILE '.cache\codex-runtimes'
$active = Join-Path $cache 'codex-primary-runtime'
if (Test-Path -LiteralPath $active) {
    Add-Line ("Runtime folder : " + $active)
    $bundle = Join-Path $active 'bundleVersion.txt'
    if (Test-Path -LiteralPath $bundle) {
        Add-Line ("Bundle version : " + (Get-Content -LiteralPath $bundle -Raw).Trim())
    }
    $psDir = Join-Path $active 'dependencies\native\powershell'
    $exe   = Join-Path $psDir 'pwsh.exe'
    $dis   = Join-Path $psDir 'pwsh.exe.disabled-backup'
    if (Test-Path -LiteralPath $exe) {
        Add-Line ("pwsh.exe       : PRESENT (will be picked up by Codex)")
        Add-Line ("pwsh version   : " + (Get-Item $exe).VersionInfo.ProductVersion)
        Add-Line ("pwsh sha256    : " + (Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash)
    } elseif (Test-Path -LiteralPath $dis) {
        Add-Line 'pwsh.exe       : DISABLED (renamed to pwsh.exe.disabled-backup) -- repaired'
    } else {
        Add-Line 'pwsh.exe       : absent'
    }
    $rc = Join-Path $psDir 'pwsh.runtimeconfig.json'
    if (Test-Path -LiteralPath $rc) {
        $rcText = Get-Content -LiteralPath $rc -Raw
        $net = ([regex]'net[0-9.]+').Match($rcText).Value
        $ver = ([regex]'"version":\s*"[0-9.]+"').Matches($rcText) | ForEach-Object { $_.Value } | Select-Object -First 1
        Add-Line ("pwsh target    : " + $net + "  " + $ver)
    }
    $prev = Get-ChildItem -LiteralPath $cache -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like 'codex-primary-runtime.previous-*' }
    Add-Line ("Rotated copies : " + @($prev).Count)
} else {
    Add-Line 'codex-primary-runtime not found. Launch Codex Desktop once.'
}

Add-Section 'Alternative shells Codex can fall back to'
foreach ($c in @(
        (Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'PowerShell\7\pwsh.exe'),
        (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe')) ) {
    if ($c -and (Test-Path -LiteralPath $c)) {
        $probe = & $c -NoProfile -Command '$PSVersionTable.PSVersion.ToString()' 2>&1
        Add-Line ("{0}`n                 version {1}" -f $c, ($probe -join '').Trim())
    }
}

Add-Section 'Recent Codex sandbox log (does it show this exit code?)'
$logDir = Join-Path $env:USERPROFILE '.codex\.sandbox'
if (Test-Path -LiteralPath $logDir) {
    $today = Join-Path $logDir ("sandbox." + (Get-Date).ToString('yyyy-MM-dd') + ".log")
    if (Test-Path -LiteralPath $today) {
        $hits = Select-String -LiteralPath $today -Pattern 'exit code -2146233082' -ErrorAction SilentlyContinue
        Add-Line ("Today's log    : " + $today)
        Add-Line ("CET crash hits : " + @($hits).Count)
        foreach ($h in (@($hits) | Select-Object -First 3)) {
            Add-Line ("  " + $h.Line.Trim().Substring(0, [Math]::Min(160, $h.Line.Trim().Length)))
        }
    } else {
        Add-Line "No log for today in $logDir"
    }
} else {
    Add-Line 'No Codex sandbox log directory found.'
}

Add-Section 'Verdict'
if ($ascii -and $ascii -notmatch 'QueueUserAPC2') {
    Add-Line 'This machine MATCHES the CET diagnosis.'
    Add-Line 'Recommended action: run codex-cet-fix.ps1'
    Add-Line 'Root fix: apply Windows updates until UBR >= 5007 (KB5044273 or later).'
} elseif ($ascii) {
    Add-Line 'This machine does NOT match the CET diagnosis.'
    Add-Line 'kernel32 already exports QueueUserAPC2, so the fix in this repo will not help.'
} else {
    Add-Line 'Inconclusive -- could not read kernel32.dll.'
}

Add-Line ''
Add-Line 'This report contains version numbers and file names only. No credentials.'

# ---------------------------------------------------------------------------

if ($Save) {
    $lines -join [Environment]::NewLine | Set-Content -LiteralPath $Save -Encoding UTF8
    Write-Host ''
    Write-Host "Saved to $Save" -ForegroundColor Green
}
