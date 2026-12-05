# codex-browser-cache-repair

**Codex 浏览器组件缓存修复工具 · v0.1.0**。本工具是非官方项目，与 OpenAI 和 Microsoft 无隶属关系。版权归 shorydh，采用 [MIT 许可证](LICENSE)。

为当前登录用户的 Windows Store 版 Codex 核查浏览器组件缓存，并从登记的 Store 包补齐缺失文件。内容冲突时保留现有文件并报告失败。

## 已验证的环境

首次实测使用的专用 Windows 虚拟机为 Windows 11 Enterprise Evaluation 26H2（26300.9457）、x64、同卷 NTFS、Windows PowerShell 5.1、原生 WSH/JScript 和已登录的非管理员用户。已验证登记的 Store 包 `OpenAI.Codex` 26.1120.6357.0 与 Browser 26.1120.50957。目标为当前用户已存在的普通 `.codex` 目录。

普通用户安装、升级、故障恢复和卸载，手动、自然定时及真实重新登录触发，原生启动器的退出传递与桌面静默，以及实际客户端使用修复后的缓存调用内置浏览器，均由相同安装与运行脚本在该专用环境完成实测。

2026-12-05，在 Windows 11 Enterprise Evaluation 26300.9974 x64 的同一普通用户环境中，Store 版 Codex 从 `26.1120.6357.0` 更新至 `26.1123.13983.0`。原登录任务自动补齐新版浏览器缓存，159 个文件的 SHA-256 全部与官方包一致。更新后的 Codex 从该缓存加载内置浏览器，实际访问本地测试页并读回验证码。

Win10、Win11 Home／Pro、其他 Windows 版本和内部版本号、ARM64、跨盘 WindowsApps、其他文件系统、加密文件、非交互用户及其他组织策略未验证。[环境、结果及限制](docs/compatibility.md)

## 下载、校验与解压

从可信发行页面取得完整安装 ZIP 及对应的 `.zip.sha256`。源码 ZIP 面向开发者。示例在普通用户的 Windows PowerShell 5.1 中运行。把两个下载文件放在当前独立目录，解压目标使用尚不存在的名称。运行包已经预构建，普通用户安装阶段只需归档内文件和 Windows 自带能力。

```powershell
$zip = '.\codex-browser-cache-repair-0.1.0.zip'
$archiveSha = ((Get-Content -Raw -LiteralPath ($zip + '.sha256')).Trim() -split '\s+')[0]
if ($archiveSha -notmatch '\A[0-9A-Fa-f]{64}\z' -or (Get-FileHash -LiteralPath $zip).Hash -ne $archiveSha) {
    throw 'The download does not match the trusted archive SHA-256.'
}
if (Test-Path -LiteralPath '.\codex-browser-cache-repair-0.1.0') { throw 'Choose a new extraction directory.' }
Expand-Archive -LiteralPath $zip -DestinationPath '.\codex-browser-cache-repair-0.1.0'
Set-Location -LiteralPath '.\codex-browser-cache-repair-0.1.0'
$release = Get-Content -Raw -LiteralPath '.\release.json' | ConvertFrom-Json
$digest = $release.BundleManifestSha256
```

## 安装（普通用户）

日常使用时，目标为实际 Codex 已创建的普通目录。仅在专用验收环境做隔离演练时，可先创建一个归属明确的独立普通目录，再把 `$target` 设为该目录的绝对路径。整套安装、验证、恢复及卸载均使用相同目标。已有陌生安装由归属检查拒绝接管。

```powershell
$target = Join-Path $env:USERPROFILE '.codex'
powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File .\Install-CodexBrowserCache.ps1 -Action Install -CodexHome $target -BundlePath .\bundle -ManifestSha256 $digest
```

返回 Installed 或 AlreadyInstalled 且退出码为 0 后，可在同一 PowerShell 会话运行一次检查。

## 手动检查与查看结果

```powershell
$runtime = Join-Path $target 'browser-deployment\Invoke-InstalledCodexBrowserCache.ps1'
powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File $runtime -CodexHome $target
$runStatus = Join-Path $target 'browser-deployment\status.json'
Get-Content -Raw -LiteralPath $runStatus
```

## 卸载

需要移除自有任务和工具文件时，在原解压目录以同一用户执行，沿用安装时的目标。

```powershell
powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File .\Install-CodexBrowserCache.ps1 -Action Uninstall -CodexHome $target
```

先确认每个命令的退出和输出再继续。安装返回 `Installed` 或 `AlreadyInstalled`，运行返回 `Deployed` 或 `AlreadyPresent`，退出均为 0。再次执行相同安装命令验证重复安装。卸载注销自有任务，保留浏览器缓存、官方包、诊断、未知及变更文件。忙碌退出 2 时等待当前进程结束再试。冲突退出 1 时先读 `ErrorKind`、`Phase` 和状态时间，保留现有文件。

升级时从完整新版安装包的目录读取其清单摘要，以相同 `$target` 和新 `bundle` 执行 `-Action Upgrade`。中断后按安装说明使用 `Recover`。`RemoteSigned` 只作用于单进程，并服从组策略。遇到来源标记或签名拒绝时保留错误，核对下载渠道与 SHA-256，并按现行策略处理。[安装、升级及恢复](docs/installation-design.md) · [发行包构建及来源](docs/distribution.md)

## 运行文件和来源

运行需要 Windows PowerShell 5.1、当前用户可读取的登记 Store 包，以及当前用户在自己的 Codex 目录下的写入权限。静默入口另需 Windows Script Host 与 JScript。安装产物含两个固定入口和两个独立版本内运行文件。安装、升级、恢复和卸载命令见 [安装说明](docs/installation-design.md)。生产运行使用 Windows 自带能力，无外部 PowerShell 模块或 Node.js 依赖。

读取当前用户的 Store 注册、发布者、签名种类和安装布局。部署前后校验预期清单及文件，齐全缓存也会比较每个期望文件的 SHA-256。发现类型、长度或文本/二进制内容冲突会保存已有文件并报告失败。额外普通文件默认保留，哈希验证仅覆盖包内预期文件；目录链接或重解析点可能导致安全拒绝。

## 并发、恢复和运行诊断

同一 CodexHome 的部署用 `browser-deployment/restore.lock` 的独占句柄互斥。忙碌立即返回，进程退出后句柄释放。每次重新取得锁仍读取实际文件；官方更新程序或其他写入者可能不使用此锁。整版首次发布使用同卷的非覆盖目录移动，部分补齐逐文件非覆盖。竞争者文件只在相符后接受。已经发布的正确文件会保留；对间断留下的暂存，仅在运行标记、计划、类型和内容摘要提供足够归属证据时清理。

标准输出给出本次 JSON。结果 `Deployed`／`AlreadyPresent` 返回 0，`Failed` 返回 1，`Busy` 返回 2。原子快照 `browser-deployment/status.json` 保存本次已落盘结果和最多七次既往运行摘要。使用 RunId、起止时间、DurationMs、Phase、ErrorKind、数量和 StatusSaved 判断当前运行；Trigger 未知时写 Unknown。Busy 或状态不可写时以当前输出和非零退出为准，旧快照仍在。快照包含与当前组件有关的本地路径，供本机诊断。历史摘要排除自由格式错误文本和绝对路径。

此实现覆盖已检查的目录、冲突和受控并发。部分补齐可能分多轮完成，外部同权程序与官方更新器可能在检查后改变文件。在 26300.9457 的首次实测中，工具逐项校验 159 个文件，首次恢复耗时约 7.2 秒，复核约 2.5–6.1 秒。实际耗时取决于组件内容与系统负载。

## 本地与托管回归

从源码工作树使用 Windows PowerShell 5.1。核心用例依赖系统自带命令和 .NET。启动器对象替身使用 Node.js 的内置模块，本机实测版本为 24.13.0。GitHub `windows-2025` 曾实测 Node.js 22.23.5；具体镜像和工具版本以作业日志为准。无需安装 npm 包、Pester 或其他框架。

```powershell
powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File .\tests\Invoke-ProjectTests.ps1 -RunName local-a
```

每轮选择未使用的 RunName。测试用自制注册资料和自制文件，运行结果及子进程原始证据留在忽略的 `.test-runs` 中。入口按顺序运行基线、D1、进程/异常和安装生命周期套件，转交第一个非零退出。`-RedactedOutput` 仅显示固定允许的检查名、结果和数字退出，不向控制台输出本机原始数据。RemoteSigned 参数只适用于各测试进程，并受组策略约束。

[Windows 工作流](.github/workflows/windows-tests.yml) 使用同一入口、PowerShell Desktop、只读仓库权限与固定 checkout 提交。手动工作流默认执行 verify；prove-failure 预先占用本次自制测试目录，验证同一入口的非零传播。每次作业报告实际镜像、OS、文件系统、PowerShell 和 Node.js 版本。托管样本只证明该作业环境中的行为。真实客户端链路以及不同客户端或文件系统的兼容性需要独立实测。 [工作流语法](https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-syntax) · [镜像说明](https://github.com/actions/runner-images/blob/main/images/windows/Windows2025-Readme.md) · [固定 checkout 提交](https://github.com/actions/checkout/commit/3d3c42e5aac5ba805825da76410c181273ba90b1)

## 证据层级

源码与第三方运行依赖见[来源说明](docs/distribution.md)。

本地回归覆盖自制包、Windows PowerShell 5.1 子进程、受控外部竞争、中断和启动器替身。托管结果来自 Windows Server runner 的自制隔离用例。普通用户生命周期、实际 WindowsApps 来源、原生 WSH 与浏览器结果来自上述专用 Windows 11 交互环境。[各验证层级](docs/compatibility.md)
