# Windows 上让 Codex App 内置 CLI 保持管理员权限

- en [English](readme/README.en.md)
- zh_CN **[简体中文](README.md)**
- zh_TW [繁體中文](readme/README.zh_TW.md)

> 适用于通过 Microsoft Store / MSIX 安装的 Codex Windows 桌面版。
>
> 相关问题：[openai/codex#25296](https://github.com/openai/codex/issues/25296)

## 问题表现

即使从开始菜单右键选择“以管理员身份运行”并通过 UAC，Codex App 内部执行命令的进程仍可能只有普通权限：

```text
ChatGPT.exe / Codex.exe
└─ codex.exe app-server
   └─ pwsh.exe

IsAdministrator=False
Mandatory Label\Medium Mandatory Level
```

这会导致安装 MSI、修改 Windows 服务、写入 `C:\Program Files` 等操作失败。

## 原因

问题不在 `config.toml`。

开始菜单的 MSIX 激活路径可能先创建一个中等完整性进程。后续即使命令行出现 `--do-not-de-elevate`，这个参数也只能阻止已有的高权限令牌被降权，不能把 `Medium` 令牌提升成 `High`。

以下配置控制的是 Codex 沙箱和批准策略，不等于 Windows UAC 管理员权限：

```toml
sandbox_mode = "danger-full-access"
approval_policy = "never"

[windows]
sandbox = "elevated"
```

官方文档说明，Windows 的 `elevated` sandbox 使用专门的低权限沙箱用户和权限边界；这里的 `elevated` 不是“让工具 shell 以 Administrator 运行”。

## 一次性验证方案

先完全关闭 Codex，然后打开“管理员 PowerShell”，执行：

```powershell
$pkg = Get-AppxPackage -Name OpenAI.Codex

$exe = @(
    (Join-Path $pkg.InstallLocation 'app\ChatGPT.exe')
    (Join-Path $pkg.InstallLocation 'app\Codex.exe')
) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1

if (-not $exe) {
    throw "未在 $($pkg.InstallLocation)\app 下找到 Codex 桌面主程序"
}

Get-Process -Name ChatGPT, Codex -ErrorAction SilentlyContinue |
    Stop-Process -Force

Start-Process -FilePath $exe -ArgumentList @('--do-not-de-elevate')
```

重新进入 Codex App 后，让内置 CLI 执行：

```powershell
$id = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($id)

[pscustomobject]@{
    User = $id.Name
    IsAdministrator = $principal.IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator
    )
    Integrity = (whoami /groups | Select-String 'Mandatory Label').Line
} | Format-List
```

成功结果应包含：

```text
IsAdministrator : True
Mandatory Label\High Mandatory Level
```

## 永久方案：最高权限计划任务 + 桌面快捷方式

下面的脚本只需要运行一次。它会：

1. 创建动态启动脚本，每次自动定位最新版 Codex 安装目录；
2. 创建 `RunLevel=Highest` 的计划任务；
3. 创建桌面快捷方式“Codex 管理员启动”；
4. 以后通过快捷方式启动时不再依赖版本号固定的 `WindowsApps` 路径。

### 安装

打开“管理员 PowerShell”，粘贴并执行：

```powershell
$ErrorActionPreference = 'Stop'

$launcherDirectory = Join-Path $env:USERPROFILE '.codex\launchers'
$launcherPath = Join-Path $launcherDirectory 'start-codex-elevated.ps1'
$taskName = 'Codex Elevated'
$shortcutPath = Join-Path ([Environment]::GetFolderPath('Desktop')) 'Codex 管理员启动.lnk'

New-Item -ItemType Directory -Path $launcherDirectory -Force | Out-Null

$launcherContent = @'
$ErrorActionPreference = 'Stop'

$package = Get-AppxPackage -Name OpenAI.Codex
if (-not $package) {
    throw '当前用户未安装 OpenAI.Codex。'
}

$executable = @(
    (Join-Path $package.InstallLocation 'app\ChatGPT.exe')
    (Join-Path $package.InstallLocation 'app\Codex.exe')
) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1

if (-not $executable) {
    throw "未在 $($package.InstallLocation)\app 下找到 Codex 桌面主程序。"
}

# 必须先关闭 Medium 权限的单实例进程，否则新启动可能只会唤醒旧实例。
Get-Process -Name ChatGPT, Codex -ErrorAction SilentlyContinue |
    Stop-Process -Force

Start-Process -FilePath $executable -ArgumentList @('--do-not-de-elevate')
'@

Set-Content -LiteralPath $launcherPath -Value $launcherContent -Encoding UTF8

$powershell = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
$action = New-ScheduledTaskAction `
    -Execute $powershell `
    -Argument ('-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $launcherPath)

$principal = New-ScheduledTaskPrincipal `
    -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) `
    -LogonType Interactive `
    -RunLevel Highest

$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -MultipleInstances IgnoreNew

Register-ScheduledTask `
    -TaskName $taskName `
    -Action $action `
    -Principal $principal `
    -Settings $settings `
    -Description 'Launch Codex Desktop elevated with --do-not-de-elevate.' `
    -Force | Out-Null

$shell = New-Object -ComObject WScript.Shell
$shortcut = $shell.CreateShortcut($shortcutPath)
$shortcut.TargetPath = "$env:SystemRoot\System32\schtasks.exe"
$shortcut.Arguments = "/run /tn `"$taskName`""
$shortcut.WorkingDirectory = [Environment]::GetFolderPath('Desktop')
$shortcut.Description = '以管理员权限启动 Codex Desktop'

$pkg = Get-AppxPackage -Name OpenAI.Codex
$icon = Join-Path $pkg.InstallLocation 'app\ChatGPT.exe'
if (-not (Test-Path -LiteralPath $icon)) {
    $icon = Join-Path $pkg.InstallLocation 'app\Codex.exe'
}
if (Test-Path -LiteralPath $icon) {
    $shortcut.IconLocation = "$icon,0"
}

$shortcut.Save()

Write-Host "已创建计划任务：$taskName"
Write-Host "已创建快捷方式：$shortcutPath"
Write-Host '以后请只通过该快捷方式启动 Codex。'
```

### 使用

以后只使用桌面的：

```text
Codex 管理员启动
```

不要再从开始菜单、任务栏原图标或普通快捷方式启动。普通启动产生的 `Medium` 单实例可能接管后续启动请求。

快捷方式会先关闭所有现有 Codex 进程，再启动高权限实例，因此启动时正在运行的 Codex 任务会短暂断开。

## 检查计划任务

```powershell
Get-ScheduledTask -TaskName 'Codex Elevated' |
    Select-Object TaskName, State,
        @{Name='RunLevel'; Expression={$_.Principal.RunLevel}},
        @{Name='Execute'; Expression={$_.Actions.Execute}},
        @{Name='Arguments'; Expression={$_.Actions.Arguments}} |
    Format-List
```

应看到：

```text
TaskName : Codex Elevated
State    : Ready
RunLevel : Highest
```

也可以检查最近一次运行结果：

```powershell
Get-ScheduledTaskInfo -TaskName 'Codex Elevated' |
    Select-Object LastRunTime, LastTaskResult
```

`LastTaskResult = 0` 表示最近一次启动脚本执行成功。

## 常见问题

### 1. 命令行已经有 `--do-not-de-elevate`，为什么还是 Medium？

因为进程最初就是从普通权限令牌启动的。该参数不能主动提权，只能保留父进程已经拥有的高权限令牌。

### 2. `sandbox_mode = "danger-full-access"` 为什么没有管理员权限？

它只取消 Codex 的文件系统和网络沙箱限制，不会绕过 Windows UAC。

### 3. `[windows] sandbox = "elevated"` 为什么没有管理员权限？

这里的 `elevated` 是 Windows 原生沙箱实现名称，不是当前用户进程的 UAC 完整性级别。

### 4. 更新 Codex 后会失效吗？

启动脚本通过 `Get-AppxPackage OpenAI.Codex` 动态获取最新安装目录，并兼容 `ChatGPT.exe` 与 `Codex.exe` 两种文件名，因此不依赖固定版本路径。

如果未来官方更改包名或主程序目录，需要同步调整候选路径。

### 5. 快捷方式启动后仍然是 Medium

依次检查：

```powershell
# 任务是否存在且使用最高权限
Get-ScheduledTask -TaskName 'Codex Elevated' |
    Select-Object TaskName, State, Principal, Actions

# 最近一次任务结果
Get-ScheduledTaskInfo -TaskName 'Codex Elevated'

# 主进程是否携带保留权限参数
Get-CimInstance Win32_Process -Filter "Name='ChatGPT.exe'" |
    Select-Object ProcessId, ParentProcessId, CommandLine
```

确认没有从开始菜单提前启动的普通权限 Codex 实例，然后重新使用管理员快捷方式。

## 卸载永久启动方案

打开 PowerShell，执行：

```powershell
$taskName = 'Codex Elevated'
$launcherPath = Join-Path $env:USERPROFILE '.codex\launchers\start-codex-elevated.ps1'
$shortcutPath = Join-Path ([Environment]::GetFolderPath('Desktop')) 'Codex 管理员启动.lnk'

Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $launcherPath -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $shortcutPath -Force -ErrorAction SilentlyContinue
```

## 权限提示

使用该快捷方式后，Codex App 内置工具 shell 会拥有管理员权限。若同时配置：

```toml
sandbox_mode = "danger-full-access"
approval_policy = "never"
```

则模型执行的本地命令同时具备管理员权限、无 Codex 沙箱限制且不再请求批准。只应在可信项目和明确了解命令影响时使用。

## 参考资料

- [GitHub：Codex Desktop launched elevated still spawns medium-integrity shell（#25296）](https://github.com/openai/codex/issues/25296)
- [OpenAI Docs：Windows sandbox](https://learn.chatgpt.com/docs/windows/windows-sandbox)
- [OpenAI Docs：Sandboxing](https://learn.chatgpt.com/docs/sandboxing)
- [OpenAI Docs：Configuration reference](https://learn.chatgpt.com/docs/config-file/config-reference)
