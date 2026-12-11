# Codex CET compat fix

Stops Codex Desktop / ChatGPT Work from dying on:

```
Fatal error. Your Windows doesn't fully support CET.
Please install all available Windows updates.
```

Process exit code `-2146233082` (`0x80131506`).

| Before | After |
|:---:|:---:|
| Every command fails with this message; the command never runs | Commands run normally, exit code `0` |

> **From the author**: my own machine is affected, and this hit me three times in one
> month (Nov 24, Dec 1, Dec 4). Each time Codex silently updated its runtime and
> re-installed the broken PowerShell. This repo exists so I stop doing it by hand.
> Questions welcome: 2996804841@qq.com

---

## What the problem is

Codex does not use your system PowerShell. It ships its own:

```
%USERPROFILE%\.cache\codex-runtimes\codex-primary-runtime\
    dependencies\native\powershell\pwsh.exe
```

That build is **PowerShell 7.6 on .NET 10**. Codex has since moved to
**PowerShell 7.7 on .NET 11** — **which crashes exactly the same way**, see below.

On Windows installs that are **missing a recent system update**, that PowerShell
**dies on startup**, and with it every command Codex tries to run. The error blames
"CET", but that message is misleading — CET being on or off is not the trigger.

Note this breaks even the most basic operations — listing a directory, reading a file —
because the failure happens before the command is ever parsed.

---

## What is actually happening

It is not "CET is disabled". It is **a missing OS API**.

When .NET 10's coreclr initialises its thread subsystem it hits this
(`dotnet/runtime`, `src/coreclr/vm/threads.cpp`):

```cpp
// When shadow stacks are enabled, support for special user-mode APCs with the
// necessary functionality is required
if (AreShadowStacksEnabled() && !UseSpecialUserModeApc())
{
    EEPOLICY_HANDLE_FATAL_ERROR_WITH_MESSAGE(COR_E_EXECUTIONENGINE,
        W("Your Windows doesn't fully support CET. "
          "Please install all available Windows updates."));
}
```

And `UseSpecialUserModeApc()` is nothing more than an export lookup
(`src/coreclr/vm/threads.h`):

```cpp
#ifdef FEATURE_SPECIAL_USER_MODE_APC
    return s_pfnQueueUserAPC2Proc != nullptr;   // = GetProcAddress(kernel32, "QueueUserAPC2")
#else
    return false;
#endif
```

So on an affected machine the chain is:

| Step | Measured on the reference machine |
|---|---|
| `AreShadowStacksEnabled()` | **returns true** |
| `GetProcAddress(kernel32, "QueueUserAPC2")` | **returns null** → `UseSpecialUserModeApc()` = false |
| Result | one true, one false → **FailFast** |

That third row is the important one: **`AreShadowStacksEnabled()` being true does not
mean CET is enabled.** On the reference machine:

- `IsUserCetAvailableInEnvironment` returns false across the board
- no IFEO entry exists
- `GetProcessMitigation` exposes no CET switch
- no related environment variable is set

Which is why the widely-reposted workaround
`Set-ProcessMitigation -Name pwsh.exe -Disable UserShadowStack` **does nothing here** —
the crash condition is a **missing OS API**, not a mitigation being on.

So why is `AreShadowStacksEnabled()` true anyway? It does not only inspect the process
mitigation; it also considers whether ntdll claims support and several build/runtime
combinations. This machine satisfies those, while the kernel has no matching export —
**that inconsistency is .NET 10 being too optimistic**, and it is the bug.

### When did this API appear

`QueueUserAPC2` is a newer export added for CET / shadow-stack scenarios. Microsoft
shipped it in a system update:

- **ntdll / kernel32 from `10.0.19041.5007`** (**KB5044273**, 2024-10-08) carries the export.
- The reference machine is on `10.0.19041.1741` — **far below it**.

As long as a machine stays at that patch level, **a .NET 10 PowerShell can never start**.

---

## What this fix does

Exactly one thing: **stop Codex from using its bundled PowerShell.**

```
pwsh.exe  ->  pwsh.exe.disabled-backup
```

When codex-core picks a shell it looks for `pwsh.exe` in candidate directories. If the
bundled directory **resolves** a `pwsh.exe`, it wins — **PATH order does not matter**
(measured: even with `C:\Program Files\PowerShell\7\` first on PATH, codex still chose
the bundled one, because the test is "does this directory resolve a pwsh.exe", not PATH
ranking).

After the rename, Codex falls back to another shell it recognises:

```
C:\Program Files\PowerShell\7\pwsh.exe                           <- recommended (7.4 LTS, .NET 8, no such check)
C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe        <- last resort
```

**PowerShell 7.4 LTS runs on .NET 8** and has no CET check at all, so it starts fine.

One rename, fully reversible, no admin rights, no registry, no system security changes.

---

## Two fixes, pick one

| | Rename (`codex-cet-fix.ps1`) | Patch-in-place (`codex-cet-shim.ps1`) |
|---|---|---|
| How | rename the bundled `pwsh.exe` so Codex falls back | put PowerShell 7.4 into the bundled folder so the **original path keeps working** |
| Pro | minimal change, one rename | every component sees a healthy `pwsh.exe`; **no "file not found"** |
| Con | a running Desktop briefly reports `error 2: file not found` | writes ~270 MB into the runtime folder |
| Use | smallest footprint, okay with one restart | no restart, no error surface (**recommended**) |

Both are overwritten by Codex runtime updates, so both want the watchdog.

---

## Quick start

### 1. Diagnose first (confirm this is your problem)

```powershell
powershell -ExecutionPolicy Bypass -File .\codex-cet-diagnose.ps1
```

Read-only, changes nothing. It reports:

- Windows build / UBR (fix threshold `UBR >= 5007`)
- whether `kernel32.dll` **actually exports `QueueUserAPC2`** (the decisive item)
- the bundled PowerShell's version and current state
- how many times this exit code appears in today's Codex log
- a final verdict on whether this diagnosis applies to you

> If you are on a new enough build (`QueueUserAPC2` present), your error has **another
> cause** and this repo will not help — the script will say so.

### 2. Apply the fix

**Patch-in-place (recommended)** — the path stays valid, so a running Desktop never
reports "file not found":

```powershell
powershell -ExecutionPolicy Bypass -File .\codex-cet-shim.ps1
```

**Rename** — smaller footprint, but a running Desktop needs one restart:

```powershell
powershell -ExecutionPolicy Bypass -File .\codex-cet-fix.ps1
```

Both are idempotent. They:

1. confirm `kernel32.dll` really lacks `QueueUserAPC2` (so nothing changes needlessly)
2. install PowerShell 7.4 LTS into the bundled folder, or rename the bundled `pwsh.exe`
3. confirm the bundled path actually starts
4. run an end-to-end self-check through `codex exec` (`-SkipSelfCheck` to skip)

A passing run looks like:

```
== Verify ==
   [ ok ] bundled path now runs PowerShell 7.4.22
   [ ok ] end-to-end: Codex ran a command through the patched path
```

### 3. Roll back

```powershell
powershell -ExecutionPolicy Bypass -File .\codex-cet-shim.ps1 -Rollback   # patch-in-place
powershell -ExecutionPolicy Bypass -File .\codex-cet-fix.ps1  -Rollback   # rename
```

The crash returns immediately, as expected.

### Parameters

| Parameter | Effect |
|---|---|
| `-Rollback` | Undo the fix |
| `-IncludePrevious` | Also patch rotated `codex-primary-runtime.previous-*` folders |
| `-SkipSelfCheck` | Skip the `codex exec` verification |
| `-Force` | Apply even when the diagnosis says it is unnecessary |

---

## Why it comes back (read this)

**Every time Codex updates its primary runtime it re-extracts the bundled `pwsh.exe`,
overwriting the fix.**

Observed on the reference machine:

| Date | Bundled PowerShell | Event |
|---|---|---|
| Nov 24 | 7.6 / .NET 10 | bundle update → crash appears → fixed by hand |
| Nov 24 | 7.6 / .NET 10 | bundle updates again (`26.1119.11507 -> 26.1123.11515`) → returns |
| Dec 1 | 7.6 / .NET 10 | returns |
| Dec 4 | 7.6 / .NET 10 | bundle update → returns (`pwsh.exe` byte-identical to the first one) |
| Dec 6 | **7.7 / .NET 11** | bundle update → returns. **The major upgrade does not help** |
| Dec 9 | 7.7 / .NET 11 | returns |

> **Dec 6 matters**: Codex moved its runtime from .NET 10 to **.NET 11**, and the CET
> check is still there. So **"wait for Codex to upgrade" is not a way out** — while
> `QueueUserAPC2` is missing, 7.6 and 7.7 fail identically. The only things worth
> waiting for are Codex switching to a .NET 8-family runtime, or the OS gaining the API.

So this is not a fix-once problem. Two options:

**a. Install 7.4 LTS so the fallback shell is always there** (recommended; the fix needs it)

```powershell
winget install --id Microsoft.PowerShell --version 7.4.22.0
```

**b. Install the watchdog, so it keeps up on its own** (recommended — the "never think
about it again" option)

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\install-watchdog.ps1
```

Registers a **per-user** scheduled task that repairs silently at logon and then every
3 minutes.

Why every 3 minutes rather than logon only: **Codex updates its runtime while you are
working.** On Dec 6 that is exactly what happened — the update landed mid-session,
`pwsh.exe` came back, and the very next command crashed. With a logon-only watchdog you
have to crash, reboot, and only then get repaired. The repetition removes that step.

| Parameter | Effect |
|---|---|
| `-Mode Task` (default) | scheduled task, logon + repetition |
| `-Mode Run` | `HKCU\...\Run` only, logon once |
| `-IntervalMinutes 3` | repetition period, minimum 1 |
| `-Uninstall` | remove the watchdog (the repair itself is untouched) |

**No administrator rights** — everything lives in the current user's task folder / `HKCU`.

<details>
<summary>Prefer to register it yourself?</summary>

```powershell
$action  = New-ScheduledTaskAction -Execute 'powershell.exe' `
             -Argument '-ExecutionPolicy Bypass -WindowStyle Hidden -File "C:\path\to\codex-cet-fix.ps1" -SkipSelfCheck'
$trigger = New-ScheduledTaskTrigger -AtLogOn
Register-ScheduledTask -TaskName 'CodexCetFix' -Action $action -Trigger $trigger
```

</details>

---

## Is it safe

- **Changes one file name.** No admin, no service, no driver, no registry.
- **Touches no system security settings.** Does not disable CET, does not change
  mitigations, does not add IFEO entries.
- **Fully reversible.** One `-Rollback` command.
- **No network, no telemetry.** Both scripts are local only.
- **Never touches credentials or config.** The diagnostic reports versions and file
  names only.

---

## What does NOT work

Tried and measured on the same machine:

| Approach | Result |
|---|---|
| `Set-ProcessMitigation -Name pwsh.exe -Disable UserShadowStack` | **No effect.** CET was never on; the crash is a missing API, not a mitigation |
| Reordering PATH so system PowerShell comes first | **No effect.** Codex resolves per-directory, not by PATH rank |
| Picking a shell in `config.toml` | **No such option.** `[windows]` only has `sandbox` / `allow_mxc` |
| Setting `integratedTerminalShell` | **No effect.** That only controls the in-window terminal, not the executor |
| Lowering sandbox privileges | **Irrelevant.** The failure happens before sandbox evaluation |

---

## What upstream should change

Any one of these would settle it for good:

1. **Codex**: ship a **.NET 8-family** PowerShell, or probe for `QueueUserAPC2` at
   startup and switch backends instead of surfacing a FailFast to the user.
2. **.NET**: `AreShadowStacksEnabled()` should not return true while `QueueUserAPC2` is
   absent; the "optimistic check + hard FailFast" pairing is the actual trap.
3. **Microsoft**: `QueueUserAPC2` arrived via a system update that locked-down fleets
   cannot always install. A null `GetProcAddress` is normal and should not kill the process.

---

## Limitations

- **Only covers the missing-`QueueUserAPC2` case.** Other startup failures are out of scope.
- **A Codex update overwriting the fix is normal** — see "Why it comes back".
- Measured on **one machine** (Win10 19045.2006); the sample is small. Measure your own
  UBR threshold with the diagnostic first.
- The export check **searches `kernel32.dll` bytes for an ASCII string**, not a proper PE
  export-table parse. Good enough here, not a general-purpose tool.
- Scripts are written for and tested on **Windows PowerShell 5.1**. The Chinese README is
  the primary document: [README.zh-CN.md](README.zh-CN.md).

---

## Files

| File | Purpose |
|---|---|
| `codex-cet-diagnose.ps1` | Read-only diagnosis; confirms whether this is your problem |
| `codex-cet-shim.ps1` | **Patch-in-place fix** (recommended) / rollback |
| `codex-cet-fix.ps1` | Rename fix / rollback |
| `scripts/install-watchdog.ps1` | Install / remove the auto-repair watchdog |
| `scripts/auto-repair.ps1` | Silent repair the watchdog calls (no window, no network) |

---

## License

MIT — see [LICENSE](LICENSE).
