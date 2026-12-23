# ChatGPT / Codex 管理员启动（Windows）

适用于 Microsoft Store / MSIX 版 ChatGPT（应用包 OpenAI.Codex）。两项可单独安装，也可同时使用。

> **推荐直接使用 AI 阅读本仓库。**

| 任务 | 触发时间 | 用途 |
| --- | --- | --- |
| **ChatGPT Admin Launch** | 登录 Windows 时 | 请求以管理员身份打开 ChatGPT。已有实例时跳过。 |
| **ChatGPT Admin Guard** | ChatGPT 启动时（事件 201） | 右键管理员启动后若检测到降权，先询问是否关闭新窗口，再请求管理员重启。 |

Guard 只匹配 60 秒内由资源管理器启动、带有 `--do-not-de-elevate` 且仍为普通权限的主进程。正常启动无需干预。重启可能中断工作，窗口未退出时不会强制结束进程。

## 安装

右键点击 [ChatGPT-Admin.ps1](https://raw.githubusercontent.com/moligod/Codex-APP-CLI-Administrator/main/ChatGPT-Admin.ps1)，选择“链接另存为”，保留 `.ps1` 后缀。检查脚本后，在脚本所在目录打开管理员 PowerShell，按需执行以下命令。

```powershell
.\ChatGPT-Admin.ps1 Install Launch
.\ChatGPT-Admin.ps1 Install Guard
```

两项均使用 `chatgpt-desktop.exe` 应用执行别名，保留 Windows UAC 确认。安装 Launch 前建议关闭 ChatGPT 自带的开机启动。遇到同名旧任务时脚本会停止，不会覆盖。

## 验证

重新登录测试 Launch，或完全退出 ChatGPT 后右键选择“以管理员身份运行”测试 Guard。让 Codex 在脚本所在目录运行以下命令。

```powershell
.\ChatGPT-Admin.ps1 Check
```

主进程应显示 `Elevated` 为 `Yes`、`PackageFamily` 为 `OpenAI.Codex_2p2nqsd0c76g0`。`ShellAdmin` 表示执行检查的终端是否有管理员权限。排查时查看 `%LOCALAPPDATA%\CodexAdminGuard\ChatGPT-Admin.log`。

## 卸载

```powershell
.\ChatGPT-Admin.ps1 Uninstall Launch
.\ChatGPT-Admin.ps1 Uninstall Guard
```
