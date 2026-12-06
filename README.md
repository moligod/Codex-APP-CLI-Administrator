# Windows 上让 Codex App 内置 CLI 保持管理员权限

ps：不想看直接发地址让AI读

> 适用于通过 Microsoft Store / MSIX 安装的 Codex Windows 桌面版。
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

## 为什么不能直接 `Start-Process ChatGPT.exe`

本仓库早期版本在管理员 PowerShell 里直接按路径运行 `WindowsApps\...\app\ChatGPT.exe`。这样确实能拿到管理员权限，但进程**没有程序包标识（package identity）**，升级时会提示“该进程没有程序包标识符”（[#1](https://github.com/moligod/Codex-APP-CLI-Administrator/issues/1)）。

实测对比（主进程及其子进程 `codex.exe`、`node.exe` 结果一致）：

| 启动方式（均在管理员 PowerShell 中执行） | 管理员 | 程序包标识 |
|---|---|---|
| `Start-Process ...\app\ChatGPT.exe`（旧版本方法） | ✅ | ❌ |
| `Invoke-CommandInDesktopPackage`（当前方法） | ✅ | ✅ |

`Invoke-CommandInDesktopPackage` 是 Windows 自带 Appx 模块的命令，会在指定 MSIX 包的上下文中启动程序，并沿用调用者的管理员令牌，所以两者都能保住。

## 一次性验证方案

先完全关闭 Codex，然后打开“管理员 PowerShell”（Windows PowerShell 5.1，即系统自带的 `powershell.exe`），执行：

```powershell
$pkg = Get-AppxPackage -Name OpenAI.Codex | Sort-Object Version -Descending | Select-Object -First 1
$app = (Get-AppxPackageManifest $pkg).Package.Applications.Application |
    Where-Object { $_.Executable -match '(^|[\\/])(ChatGPT|Codex)\.exe$' } |
    Select-Object -First 1

if (-not $app) {
    throw "未在 $($pkg.PackageFullName) 的清单中找到 Codex 桌面主程序"
}

$exe = Join-Path $pkg.InstallLocation ($app.Executable -replace '/', '\')

Get-Process -Name ChatGPT, Codex -ErrorAction SilentlyContinue |
    Stop-Process -Force
Start-Sleep -Seconds 2

Invoke-CommandInDesktopPackage `
    -PackageFamilyName $pkg.PackageFamilyName `
    -AppId $app.Id `
    -Command $exe `
    -Args '--do-not-de-elevate' `
    -PreventBreakaway
```

重新进入 Codex App 后，让内置 CLI 执行：

```powershell
Add-Type -Namespace Win32 -Name Pkg -MemberDefinition @'
[DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
public static extern int GetCurrentPackageFullName(ref int length, System.Text.StringBuilder name);
'@
$len = 256; $sb = [Text.StringBuilder]::new($len)
$rc = [Win32.Pkg]::GetCurrentPackageFullName([ref]$len, $sb)

$id = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($id)

[pscustomobject]@{
    User = $id.Name
    IsAdministrator = $principal.IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator
    )
    Integrity = (whoami /groups | Select-String 'Mandatory Label').Line
    Package = if ($rc -eq 0) { $sb.ToString() } else { "无程序包标识 (rc=$rc)" }
} | Format-List
```

成功结果应包含：

```text
IsAdministrator : True
Integrity       : Mandatory Label\High Mandatory Level ...
Package         : OpenAI.Codex_<版本号>_x64__2p2nqsd0c76g0
```

## 永久方案：最高权限计划任务 + 桌面快捷方式

下面的脚本只需要运行一次。它会：

1. 创建动态启动脚本，每次自动定位最新版 Codex 安装目录，并以带程序包标识的方式启动；
2. 创建 `RunLevel=Highest` 的计划任务；
3. 创建桌面快捷方式“Codex 管理员启动”（图标另存一份，更新后不会变成空白）；
4. 以后通过快捷方式启动时不再依赖版本号固定的 `WindowsApps` 路径。

### 安装

打开“管理员 PowerShell”，粘贴并执行（旧版本用户直接重新执行即可覆盖）：

```powershell
$ErrorActionPreference = 'Stop'

$launcherDirectory = Join-Path $env:USERPROFILE '.codex\launchers'
$launcherPath = Join-Path $launcherDirectory 'start-codex-elevated.ps1'
$iconPath = Join-Path $launcherDirectory 'codex.ico'
$taskName = 'Codex Elevated'
$shortcutPath = Join-Path ([Environment]::GetFolderPath('Desktop')) 'Codex 管理员启动.lnk'

New-Item -ItemType Directory -Path $launcherDirectory -Force | Out-Null

$launcherContent = @'
$ErrorActionPreference = 'Stop'

$package = Get-AppxPackage -Name OpenAI.Codex | Sort-Object Version -Descending | Select-Object -First 1
if (-not $package) {
    throw '当前用户未安装 OpenAI.Codex。'
}

$app = (Get-AppxPackageManifest $package).Package.Applications.Application |
    Where-Object { $_.Executable -match '(^|[\\/])(ChatGPT|Codex)\.exe$' } |
    Select-Object -First 1
if (-not $app) {
    throw "未在 $($package.PackageFullName) 的清单中找到 Codex 桌面主程序。"
}

$executable = Join-Path $package.InstallLocation ($app.Executable -replace '/', '\')

# 必须先关闭 Medium 权限的单实例进程，否则新启动可能只会唤醒旧实例。
Get-Process -Name ChatGPT, Codex -ErrorAction SilentlyContinue |
    Stop-Process -Force
Start-Sleep -Seconds 2

# 在 MSIX 包上下文中启动：保留管理员令牌，同时具备程序包标识（否则升级会报“没有程序包标识符”）。
Invoke-CommandInDesktopPackage `
    -PackageFamilyName $package.PackageFamilyName `
    -AppId $app.Id `
    -Command $executable `
    -Args '--do-not-de-elevate' `
    -PreventBreakaway
'@

# 用带 BOM 的 UTF-8 保存，避免 Windows PowerShell 5.1 把中文读成乱码。
[IO.File]::WriteAllText($launcherPath, $launcherContent, [Text.UTF8Encoding]::new($true))

$powershell = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
$action = New-ScheduledTaskAction `
    -Execute $powershell `
    -Argument ('-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}"' -f $launcherPath)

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
    -Description 'Launch Codex Desktop elevated (with package identity) and --do-not-de-elevate.' `
    -Force | Out-Null

# 图标另存到启动器目录，避免快捷方式指向带版本号的路径、更新后图标丢失。
$pkg = Get-AppxPackage -Name OpenAI.Codex | Sort-Object Version -Descending | Select-Object -First 1
$iconSource = @(
    (Join-Path $pkg.InstallLocation 'app\ChatGPT.exe')
    (Join-Path $pkg.InstallLocation 'app\Codex.exe')
) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if ($iconSource) {
    Add-Type -AssemblyName System.Drawing
    $stream = [IO.File]::Create($iconPath)
    try { [Drawing.Icon]::ExtractAssociatedIcon($iconSource).Save($stream) } finally { $stream.Close() }
}

$shell = New-Object -ComObject WScript.Shell
$shortcut = $shell.CreateShortcut($shortcutPath)
$shortcut.TargetPath = "$env:SystemRoot\System32\schtasks.exe"
$shortcut.Arguments = "/run /tn `"$taskName`""
$shortcut.WorkingDirectory = [Environment]::GetFolderPath('Desktop')
$shortcut.WindowStyle = 7
$shortcut.Description = '以管理员权限启动 Codex Desktop'
if (Test-Path -LiteralPath $iconPath) {
    $shortcut.IconLocation = "$iconPath,0"
}
$shortcut.Save()

Write-Host "已创建计划任务：$taskName"
Write-Host "已创建快捷方式：$shortcutPath"
Write-Host '以后请只通过该快捷方式启动 Codex。'
```

### 可选：登录时自动以管理员启动

Codex 自带的开机自启动走 MSIX 激活路径，只能得到普通权限。想要开机就是管理员权限，在管理员 PowerShell 中执行：

```powershell
# 给计划任务加上“登录时”触发器
$user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
Set-ScheduledTask -TaskName 'Codex Elevated' -Trigger (New-ScheduledTaskTrigger -AtLogOn -User $user) | Out-Null
```

然后到“设置 → 应用 → 启动”里关闭 Codex / ChatGPT 自带的自启动，避免先起一个普通权限实例。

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

启动脚本通过 `Get-AppxPackage OpenAI.Codex` 动态获取最新安装目录，并从包清单中读取主程序（兼容 `ChatGPT.exe` 与 `Codex.exe`），因此不依赖固定版本路径。

如果未来官方更改包名，需要同步调整 `OpenAI.Codex`。

### 5. 升级时提示“该进程没有程序包标识符”

这是旧版本启动脚本直接 `Start-Process ...\ChatGPT.exe` 导致的，见上文“为什么不能直接 `Start-Process ChatGPT.exe`”。重新执行一次“安装”脚本，覆盖为 `Invoke-CommandInDesktopPackage` 版本即可。

### 6. Codex 自动更新后又变回 Medium

Codex 应用内更新完成后会自己重启，重启走的是 MSIX 激活路径，得到的是普通权限实例。这时再点一次“Codex 管理员启动”即可（它会先关闭普通实例再以管理员身份启动）。

### 7. 给 `ChatGPT.exe` 勾选“以管理员身份运行此程序”有用吗？

基本没用。这个兼容性设置写在 `HKCU\...\AppCompatFlags\Layers`，按包含版本号的完整路径匹配，每次更新都会失效；而且开始菜单、自启动、更新重启走的 MSIX 激活路径并不会应用它。

### 8. 快捷方式启动后仍然是 Medium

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

打开管理员 PowerShell，执行：

```powershell
$taskName = 'Codex Elevated'
$launcherDirectory = Join-Path $env:USERPROFILE '.codex\launchers'
$shortcutPath = Join-Path ([Environment]::GetFolderPath('Desktop')) 'Codex 管理员启动.lnk'

Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
Remove-Item -LiteralPath (Join-Path $launcherDirectory 'start-codex-elevated.ps1') -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath (Join-Path $launcherDirectory 'codex.ico') -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $shortcutPath -Force -ErrorAction SilentlyContinue
```

如果之前关闭过 Codex 自带的自启动，可以到“设置 → 应用 → 启动”重新打开。

## 权限提示

使用该快捷方式后，Codex App 内置工具 shell 会拥有管理员权限。若同时配置：

```toml
sandbox_mode = "danger-full-access"
approval_policy = "never"
```

则模型执行的本地命令同时具备管理员权限、无 Codex 沙箱限制且不再请求批准。只应在可信项目和明确了解命令影响时使用。

## 参考资料

- [GitHub：Codex Desktop launched elevated still spawns medium-integrity shell（#25296）](https://github.com/openai/codex/issues/25296)
- [Microsoft Docs：Invoke-CommandInDesktopPackage](https://learn.microsoft.com/powershell/module/appx/invoke-commandindesktoppackage)
- [OpenAI Docs：Windows sandbox](https://learn.chatgpt.com/docs/windows/windows-sandbox)
- [OpenAI Docs：Sandboxing](https://learn.chatgpt.com/docs/sandboxing)
- [OpenAI Docs：Configuration reference](https://learn.chatgpt.com/docs/config-file/config-reference)
