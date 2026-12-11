# Codex CET 兼容修复

让 Codex Desktop / ChatGPT Work 的本地命令执行不再崩在这一句：

```
Fatal error. Your Windows doesn't fully support CET.
Please install all available Windows updates.
```

进程退出码 `-2146233082`（`0x80131506`）。

| 修复前 | 修复后 |
|:---:|:---:|
| 每条命令都以这段报错收场，命令根本没跑 | 命令正常执行，退出码 `0` |

> **作者的话**：我自己的机器就是受害者，一个月内被这个问题打断了三次（11-24、12-01、12-04）。
> 每次都是 Codex 悄悄更新了运行时，把坏掉的 PowerShell 又装回来。这个仓库就是为了不用再手动折腾。
> 欢迎来讨论：2996804841@qq.com

---

## 问题是什么

Codex 会不自带地用系统里的 PowerShell 来跑命令，而是**自带一份** `pwsh.exe`：

```
%USERPROFILE%\.cache\codex-runtimes\codex-primary-runtime\
    dependencies\native\powershell\pwsh.exe
```

这份 PowerShell 是 **PowerShell 7.6 + .NET 10**。Codex 后来又升到了 **PowerShell 7.7 + .NET 11**——**一样崩**，见下。

在**没有安装足够新系统更新**的 Windows 上，这份 PowerShell **一启动就死**，codex 自己的命令执行器随之全线失败。报错信息怪在 "CET" 头上，但那句话是误导——真正的原因跟 CET 开关没关系。

关键点：**它连读文件、列目录这种最基础的操作都做不了**，因为失败发生在 PowerShell 进程启动阶段，命令还没来得及解析。

---

## 实际发生了什么

不是 CET 没开，是**系统缺一个 API**。

.NET 10 的 coreclr 在启动线程子系统时会走到这么一段（`dotnet/runtime`，`src/coreclr/vm/threads.cpp`）：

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

而 `UseSpecialUserModeApc()` 的实现**只是查一个导出函数**（`src/coreclr/vm/threads.h`）：

```cpp
#ifdef FEATURE_SPECIAL_USER_MODE_APC
    return s_pfnQueueUserAPC2Proc != nullptr;   // = GetProcAddress(kernel32, "QueueUserAPC2")
#else
    return false;
#endif
```

于是在本机上的判定链是：

| 环节 | 本机实测 |
|---|---|
| `AreShadowStacksEnabled()` | **真的返回 true** |
| `GetProcAddress(kernel32, "QueueUserAPC2")` | **返回 null** → `UseSpecialUserModeApc()` = false |
| 结果 | 两个条件一个真一个假 → **FailFast** |

第三行是关键：**`AreShadowStacksEnabled()` 为 true 不等于"CET 开着"**。实测这台机器上：

- `IsUserCetAvailableInEnvironment` 全部返回 false
- 没有任何 IFEO 条目
- `GetProcessMitigation` 拿不到 CET 开关
- `SET` 里没有相关环境变量

也就是说，**社区里流传的 `Set-ProcessMitigation -Name pwsh.exe -Disable UserShadowStack` 在这类机器上完全无效**——因为崩溃条件不是"mitigation 开着"，而是"**系统 API 不存在**"。

那为什么 `AreShadowStacksEnabled()` 还是 true？它并不只看进程 mitigation，还会看 ntdll 是否声称支持，以及编译期/运行期的一些组合条件。这台机器满足了那些条件，但内核却没有对应的导出函数——**这个不一致本身就是 .NET 10 的判定过于乐观**。

### 这个 API 是什么时候有的

`QueueUserAPC2` 是 Windows 为 CET/shadow-stack 场景新增的导出。微软把相关修复做进了系统更新：

- **ntdll / kernel32 `10.0.19041.5007` 起**（对应 **KB5044273**，2024-10-08）才会带这个导出。
- 本机是 `10.0.19041.1741`，**差得很远**。

所以只要系统停在这个 patch level，**.NET 10 的 PowerShell 在这台机器上永远起不来**。

---

## 这个修复做了什么

就一件事：**让 Codex 别用它自带的那份 PowerShell。**

```
pwsh.exe  →  pwsh.exe.disabled-backup
```

codex-core 决定用哪个 shell 时，会在候选目录里找 `pwsh.exe`。自带目录里只要**能解析到** `pwsh.exe`，它就会优先用自带的那份——**PATH 顺序再靠前也没用**（实测：即使 `C:\Program Files\PowerShell\7\` 在 PATH 最前，codex 仍选自带目录，因为判定依据是"这个目录里有没有可直接解析的 pwsh.exe"，而不是 PATH 排名）。

把自带的那份改名后，codex 会回退到它认得的其他 shell，比如：

```
C:\Program Files\PowerShell\7\pwsh.exe      ← 推荐（7.4 LTS，.NET 8，没有这个检查）
C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe   ← 兜底
```

**PowerShell 7.4 LTS 基于 .NET 8**，压根没有那段 CET 检查，所以能在这台机器上正常跑。

一个改名、完全可回退、不需要管理员权限、不动注册表、不动系统安全设置。

---

## 两种修法，选一个

| | 改名版（`codex-cet-fix.ps1`） | 置入版（`codex-cet-shim.ps1`） |
|---|---|---|
| 做法 | 把自带 `pwsh.exe` 改名，让 Codex 回退到别的 shell | 把 PowerShell 7.4 直接放进自带目录，让原路径**依然有效** |
| 优点 | 改动极小，只有一次改名 | 所有组件看到的都是一个健康的 `pwsh.exe`，**不会出现"文件不存在"** |
| 缺点 | 正在跑的 Desktop 会先撞一次 `错误 2 系统找不到指定的文件` | 往 runtime 目录里写约 270 MB |
| 适用 | 想最小改动、能接受重启一次 | 不想重启、不想看到任何报错（**推荐**） |

两者都被 Codex 的 runtime 更新覆盖，都要配看门狗。

---

## 快速开始

### 1. 先诊断（确认你中的是这个问题）

```powershell
powershell -ExecutionPolicy Bypass -File .\codex-cet-diagnose.ps1
```

只读，不改任何东西。它会告诉你：

- Windows build / UBR（修复阈值 `UBR >= 5007`）
- `kernel32.dll` **到底有没有 `QueueUserAPC2`**（决定性一项）
- 自带 PowerShell 的版本与当前状态
- 今天 Codex 日志里这个退出码出现了几次
- 最后给一句判定：你这台机器**是不是**这个问题

> 如果你装的是新版系统（`QueueUserAPC2` 存在），那你的报错**另有原因**，本仓库帮不上，脚本会直接告诉你。

### 2. 修复

**置入版（推荐）** —— 路径保持有效，运行中的 Desktop 不会报"文件不存在"：

```powershell
powershell -ExecutionPolicy Bypass -File .\codex-cet-shim.ps1
```

**改名版** —— 改动更小，但正在跑的 Desktop 需要重启一次：

```powershell
powershell -ExecutionPolicy Bypass -File .\codex-cet-fix.ps1
```

两个都是幂等的，重复跑没事。会做的事：

1. 确认 `kernel32.dll` 确实缺 `QueueUserAPC2`（不然不白改）
2. 把 PowerShell 7.4 LTS 放进自带目录（置入版），或把自带 `pwsh.exe` 改名（改名版）
3. 确认自带路径真的能启动
4. 用 `codex exec` 端到端自检一次（`-SkipSelfCheck` 可跳过）

自检通过长这样：

```
== Verify ==
   [ ok ] bundled path now runs PowerShell 7.4.22
   [ ok ] end-to-end: Codex ran a command through the patched path
```

### 3. 回退

```powershell
powershell -ExecutionPolicy Bypass -File .\codex-cet-shim.ps1 -Rollback   # 置入版
powershell -ExecutionPolicy Bypass -File .\codex-cet-fix.ps1  -Rollback   # 改名版
```

回退后崩溃会立刻复发，这是预期行为。

### 参数

| 参数 | 作用 |
|---|---|
| `-Rollback` | 撤销修复 |
| `-IncludePrevious` | 连同 `codex-primary-runtime.previous-*` 历史目录一起处理 |
| `-SkipSelfCheck` | 跳过 `codex exec` 自检 |
| `-Force` | 即使诊断说不需要，也强制执行 |

---

## 为什么会复发（重要）

**Codex 每次更新 primary runtime，都会重新解包它自带的 `pwsh.exe`，修复就被覆盖。**

实测时间线（同一台机器）：

| 日期 | bundle 里的 PowerShell | 事件 |
|---|---|---|
| 11-24 | 7.6 / .NET 10 | bundle 更新 → 崩溃首次出现 → 手动修复 |
| 11-24 | 7.6 / .NET 10 | bundle 再次更新（`26.1119.11507 → 26.1123.11515`）→ 复发 |
| 12-01 | 7.6 / .NET 10 | 复发 |
| 12-04 | 7.6 / .NET 10 | bundle 更新 → 复发（`pwsh.exe` 与首次逐字节相同） |
| 12-06 | **7.7 / .NET 11** | bundle 更新 → 复发。**升级大版本也没用** |
| 12-09 | 7.7 / .NET 11 | 复发 |

> **12-06 那次很重要**：Codex 把自带运行时从 .NET 10 升到了 **.NET 11**，那段 CET 检查还在。
> 也就是说**"等 Codex 升级运行时"这条自救路径是走不通的**——只要 `QueueUserAPC2` 缺失，7.6 和 7.7 一样崩。
> 真正能等的只有两个：Codex 换用 .NET 8 系运行时，或者系统补上那个 API。

所以这不是"修一次就完事"的问题。两个办法：

**a. 装个 7.4 LTS，让替代 shell 一直在**（推荐，本修复的前提）

```powershell
winget install --id Microsoft.PowerShell --version 7.4.22.0
```

**b. 挂成看门狗，让它自动跟上 runtime 更新**（推荐，这是"再也不用管"的做法）

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\install-watchdog.ps1
```

注册一个**每用户**的计划任务：登录时跑一次，之后每 3 分钟跑一次，静默执行修复。

为什么要"每 3 分钟"而不是"只在登录时"——因为 **Codex 会在你正在干活的时候更新运行时**。
12-06 那次就是：更新发生在使用中，`pwsh.exe` 被装回来，下一次命令立刻崩。
只在登录时跑的话，你得先崩一次、重启、才能修好；带重复触发就不用管了。

| 参数 | 作用 |
|---|---|
| `-Mode Task`（默认） | 计划任务，登录 + 按间隔重复 |
| `-Mode Run` | 只写 `HKCU\...\Run`，仅登录时跑一次 |
| `-IntervalMinutes 3` | 重复间隔，最小 1 |
| `-Uninstall` | 卸载看门狗（修复本身不受影响） |

全程**不需要管理员**，全部写在当前用户的计划任务目录 / `HKCU` 下。

<details>
<summary>不想用脚本，自己注册也行</summary>

```powershell
$action  = New-ScheduledTaskAction -Execute 'powershell.exe' `
             -Argument '-ExecutionPolicy Bypass -WindowStyle Hidden -File "C:\path\to\codex-cet-fix.ps1" -SkipSelfCheck'
$trigger = New-ScheduledTaskTrigger -AtLogOn
Register-ScheduledTask -TaskName 'CodexCetFix' -Action $action -Trigger $trigger
```

</details>

---

## 安全吗

- **只改一个文件名。** 没有管理员权限，没有服务，没有驱动，没有注册表。
- **不碰系统安全设置。** 不关 CET、不动 mitigation、不加 IFEO。
- **完全可回退。** `-Rollback` 一条命令。
- **不联网、不收集数据。** 两个脚本都是纯本地。
- **不碰任何凭据/配置。** 诊断脚本只报告版本号与文件名。

---

## 实测无效的做法

同一台机器，逐一验过：

| 做法 | 结果 |
|---|---|
| `Set-ProcessMitigation -Name pwsh.exe -Disable UserShadowStack` | **无效**。CET 根本没开，崩溃条件是缺 API，不是 mitigation |
| 调整 PATH，让系统 PowerShell 排在前面 | **无效**。codex 按"自带目录里有没有 pwsh.exe"判定，不看 PATH 排名 |
| 在 `config.toml` 里指定 shell | **没有这个配置项**。`[windows]` 段只有 `sandbox` / `allow_mxc` |
| 设置 `integratedTerminalShell` | **无效**。那只管窗口里的集成终端，不管命令执行器 |
| 降低沙箱权限 | **无关**。失败发生在沙箱判定之前 |

---

## 上游应该怎么改

根子有两条，哪条都能一劳永逸：

1. **Codex 侧**：自带运行时改用 **.NET 8 系**的 PowerShell，或者在启动前探测 `QueueUserAPC2`，缺了就换个后端，而不是把一个 FailFast 暴露给用户。
2. **.NET 侧**：`AreShadowStacksEnabled()` 不应该在 `QueueUserAPC2` 缺失时仍返回 true；这个"乐观判定 + 硬性 FailFast"的组合就是个坑。
3. **微软侧**：`QueueUserAPC2` 的引入被绑在系统更新里，而更新在部分企业/锁定环境里装不上。缺 API 时 `GetProcAddress` 返回 null 是正常的，不该让进程直接死。

---

## 局限

- **只对"缺 `QueueUserAPC2`"这一类有效。** 别的启动失败它不管。
- **修复后被 Codex 更新覆盖是常态**，见上面"为什么会复发"。
- 我用的是**一台机器**（Win10 19045.2006），样本小。你机器上的 UBR 阈值建议先用诊断脚本自己量。
- 判断导出用的是**在 `kernel32.dll` 字节流里搜 ASCII 字符串**，不是严谨的 PE 导出表解析。对本问题足够，但不是通用工具。
- 脚本在 **Windows PowerShell 5.1** 下写的，也是在那上面测的。

---

## 文件

| 文件 | 作用 |
|---|---|
| `codex-cet-diagnose.ps1` | 只读诊断，确认是不是这个问题 |
| `codex-cet-shim.ps1` | **置入版修复**（推荐）/ 回退 |
| `codex-cet-fix.ps1` | 改名版修复 / 回退 |
| `scripts/install-watchdog.ps1` | 注册 / 卸载自动修复看门狗 |
| `scripts/auto-repair.ps1` | 看门狗调用的静默修复（不联网、无窗口） |

---

## 许可证

MIT — 见 [LICENSE](LICENSE)。
