# 安装、升级与卸载

适用于在已验证环境中以普通用户使用 Windows Store 版 Codex 的情形。专用实机已完成安装、升级、故障恢复和卸载。现用旧工具及任务的迁移由归属确认与单独授权决定。[已验证环境与边界](compatibility.md)

## 运行文件

| 安装位置（相对 CodexHome） | 文件和作用 |
| --- | --- |
| `browser-deployment/Start-CodexBrowserDeployment.js` | 固定 WSH 入口，启动 Windows PowerShell 5.1，隐藏窗口、等待并传递退出码 |
| `browser-deployment/Invoke-InstalledCodexBrowserCache.ps1` | 固定分派入口。共享安装租约内验证当前完整版本，再运行版本目录中的恢复入口 |
| `browser-deployment/releases/<Slot>/Restore-CodexBrowserCache.ps1` | 该版本的 Store 恢复入口 |
| `browser-deployment/releases/<Slot>/CodexBrowserCache.psm1` | 该版本的部署模块，保留登记 Store 信任校验与完整文件校验 |

`New-CodexBrowserCacheBundle.ps1` 从实际源码创建完整四文件及 `bundle.json`。先核验来源版本，再通过可信渠道保留返回的清单 SHA-256。安装时必须同时提供目录和该摘要；安装器核对清单身份、四个名称和摘要。构建工具、安装入口及其模块在安装用的源目录提供。生产恢复不依赖 Node.js。

## 操作约定

首次安装、日常运行和卸载请分别按 [README](../README.md) 操作。升级时在新版安装包的解压目录读取 release.json 中的 BundleManifestSha256，沿用原目标。从该目录在普通用户 PowerShell 执行：

```powershell
$digest = (Get-Content -Raw -LiteralPath .\release.json | ConvertFrom-Json).BundleManifestSha256
powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File .\Install-CodexBrowserCache.ps1 -Action Upgrade -CodexHome $target -BundlePath .\bundle -ManifestSha256 $digest
```

中断后，在同一目标恢复已登记操作。

```powershell
powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File .\Install-CodexBrowserCache.ps1 -Action Recover -CodexHome $target
```

结果为 JSON。成功操作和已达到目标返回 0，失败返回 1，安装租约忙碌返回 2。忙碌时待在途运行结束再重试。首次安装登记当前用户交互主体、最低运行级别的任务。计时首发约一分钟，此后每五分钟，另有当前用户登录后十秒触发。专用 Windows 11 已用实际任务实例分别验证手动、计时和重新登录触发，原生 WSH 实测退出 0、1、2 及桌面静默。工具仅使用计时和登录触发。手工入口为安装目录的固定 JScript，或在新进程用 `-File` 调固定 PowerShell 分派脚本。版本目录供工具内部使用。

## 协调、归属及恢复

- 安装租约是 `browser-deployment/install.lock`。分派脚本持共享读句柄直到版本内恢复完成，维护持独占句柄。运行锁 `restore.lock` 继续保护缓存与状态。固定两个引导文件在升级间摘要一致；引导变更需要独立迁移。
- `install-state.json` 绑定目标规范路径、当前用户 SID、安装 ID、稳定任务名、两个引导摘要和版本目录元数据。任务按实际描述标记、当前用户及动作/触发/权限匹配归属。陌生任务/目录拒绝接管。
- 首次及升级先验证完整包。维护先持久化待恢复记录，再准备完整不可变版本并核验，之后更新已证任务并原子提交活动指针。在途运行阻止维护；维护中的新启动或检测到挂起记录会返回 Busy。发生文件准备或任务切换失败时，按记录恢复旧版和原启用状态。进程中断后可用 `Recover`，或让下次维护在取得锁后先恢复。无法确认归属或文件完整性时保留现场并报失败。
- 卸载先停用并注销已证任务，再按摘要删除工具拥有的文件。失败保留续办记录，重复运行可恢复。保留缓存、官方包、`status.json`、运行暂存、未知和已变化的文件。保留安装锁和已卸载归属记录，以便重复调用明确判定。版本目录存在陌生文件时保留。安装器不会自动迁移已有工具。

## 验收用例

本地与托管隔离回归使用自制包、真实文件、PowerShell 子进程和任务替身。专用 Windows 11 对应实测采用真实普通用户、任务、运行缓存和原生 WSH。下表列出生命周期验证用例及对应证据类型。[证据层级和环境](compatibility.md)

| 用例 | 前提与操作 | 预期及 VM 原始证据 |
| --- | --- | --- |
| I01 首次 | 普通用户空目标，安装可信四文件包 | 完整摘要、任务 XML、主体和实际退出；最终启用 |
| I02 缺件或混版 | 自制包删模块或改内容 | 拒绝启用，文件和任务前后对照 |
| I03 重复 | 同版本重跑 | 同安装 ID、摘要、动作和启用状态 |
| I04 陌生任务 | 同名异主体/动作或描述 | 前后 XML 保持，冲突结果 |
| I05 陌生目录 | 自制哨兵、未知记录及真实目录联接 | 哨兵前后摘要、链接属性和安全拒绝 |
| I06 升级 | 用可追溯 A/B 完整版本升级再运行 | 两清单、任务动作、状态、实际成功版本 |
| I07 失败回滚 | 在自有测试版制造文件或任务变更失败 | 旧版本摘要、任务配置和实际运行 |
| I08 运行协调 | 自有入口已持锁，再启动维护及新的入口 | 实际 PID、同步点、退出和活动版本 |
| I09 卸载与重试 | 已安装有自有缓存、陌生哨兵，锁住已证文件后卸载并重试 | 真注销、退出、缓存和状态前后摘要、残留与重复结果 |
| I10 中断维护 | 在专用 VM 审阅后的测试版本里中断自有升级，恢复 | PID、待恢复记录与恢复前后任务、当前版本和实际运行 |
