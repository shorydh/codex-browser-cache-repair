# 构建与分发

`codex-browser-cache-repair`（Codex 浏览器组件缓存修复工具）是非官方项目。项目自有源码、文档及自制样本采用 MIT 许可证，版权署名 shorydh。[许可正文](../LICENSE)

## 两种 ZIP

普通用户下载 `codex-browser-cache-repair-0.1.0.zip` 和同名 `.zip.sha256`。安装 ZIP 含安装与卸载入口、源码、测试、说明、预构建的四个运行文件、`bundle/bundle.json` 和逐文件清单 `release.json`。手工检查、错误诊断及卸载步骤见 [README](../README.md)。

`codex-browser-cache-repair-0.1.0-source.zip` 提供同一快照的源码，供审阅。两份 ZIP 的 SHA-256 均列入 `SHA256SUMS.txt`。请从可信发布渠道取得校验值。发行件未签名。

## 从源码提交构建

在 Windows PowerShell 5.1 打开对应提交的干净 Git 工作树。Git 和 .NET 用于构建。请选择空输出目录。归档构建器核对导出与提交对象，生成运行清单和逐文件 SHA-256；构建收据包含本地路径，供构建者留存。

```powershell
$revision = git rev-parse HEAD
New-Item -ItemType Directory -Path .\dist -ErrorAction Stop | Out-Null
powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File .\New-CodexBrowserCacheArchive.ps1 -Version 0.1.0 -SourceRevision $revision -Destination .\dist
```

## 组件来源

运行脚本以当前用户登记的官方 Store 包为来源。Windows、Microsoft Store、Codex 及其浏览器组件由各自官方渠道提供。分发清单只包含项目文件及这些文件的构建结果。开发测试使用 Node.js 内置模块及固定提交的 GitHub Actions checkout 引用。安装和运行依赖 Windows 系统能力。
