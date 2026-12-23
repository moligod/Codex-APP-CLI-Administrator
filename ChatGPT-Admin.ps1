#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateSet('Check','Run','Install','Uninstall')][string]$Mode = 'Check',
    [ValidateSet('Guard','Launch')][string]$Task
)
if ($Mode -ne 'Check' -and !$Task) { throw '请指定 -Task Guard 或 -Task Launch。' }
if ($Task -eq 'guard') { $Task = 'Guard' } elseif ($Task -eq 'launch') { $Task = 'Launch' }
$ErrorActionPreference = 'Stop'
$taskName = "ChatGPT Admin $Task"
$family = 'OpenAI.Codex_2p2nqsd0c76g0'
$folder = Join-Path $env:LOCALAPPDATA 'CodexAdminGuard'
$installed = Join-Path $folder "$Task.ps1"
$log = Join-Path $folder 'ChatGPT-Admin.log'
$aliasPath = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\chatgpt-desktop.exe'
$channel = 'Microsoft-Windows-AppModel-Runtime/Admin'
$query = "*[System[Provider[@Name='Microsoft-Windows-AppModel-Runtime'] and EventID=201] and EventData[Data[@Name='ApplicationName']='$family!App' and Data[@Name='ImageName']='ChatGPT.exe']]"
$session = (Get-Process -Id $PID).SessionId

function Write-GuardLog($message) {
    Add-Content -LiteralPath $log -Encoding UTF8 -Value "$(Get-Date -Format s) $message"
}

function Set-GuardTask {
    $ps = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    $arguments = '-NoProfile -NonInteractive -WindowStyle Minimized -File "{0}" -Mode Run -Task {1}' -f $installed,$Task
    $user = [Security.Principal.WindowsIdentity]::GetCurrent()
    $old = Get-ScheduledTask -TaskPath '\' | Where-Object TaskName -eq $taskName
    if ($old) {
        if ($old.Actions.Count -ne 1 -or $old.Actions.Execute -ne $ps -or
            $old.Actions.Arguments -ne $arguments -or $old.Principal.RunLevel -ne 'Limited' -or
            $old.Principal.UserId -notin @($user.Name,$user.User.Value,($user.Name -split '\\')[-1])) {
            throw '同名任务属于其他安装，已保留。请先检查原任务。'
        }
        if ($Mode -eq 'Uninstall') {
            Unregister-ScheduledTask -InputObject $old -Confirm:$false
            Remove-Item -LiteralPath $installed -ErrorAction SilentlyContinue
            return
        }
        throw '已安装。升级前请先卸载本版任务。'
    }
    if ($Mode -eq 'Uninstall') { return }
    if (Test-Path -LiteralPath $installed) { throw "已有文件，未覆盖 $installed" }
    if ($Task -eq 'Launch') {
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user.Name
        $description = '登录 Windows 时请求以管理员身份启动 ChatGPT。'
    } else {
        $description = '检查 ChatGPT 降权特征，经本人确认后请求 UAC 重启。'
        $trigger = New-CimInstance -CimClass (Get-CimClass -Namespace 'root/Microsoft/Windows/TaskScheduler' -ClassName MSFT_TaskEventTrigger) -ClientOnly
        $trigger.Enabled = $true
        $trigger.Subscription = "<QueryList><Query Id='0' Path='$channel'><Select Path='$channel'>$query</Select></Query></QueryList>"
    }
    $action = New-ScheduledTaskAction -Execute $ps -Argument $arguments
    $principal = New-ScheduledTaskPrincipal -UserId $user.Name -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 2)
    [void][IO.Directory]::CreateDirectory($folder)
    [IO.File]::Copy($PSCommandPath, $installed, $false)
    try {
        Register-ScheduledTask -TaskName $taskName -TaskPath '\' -Trigger $trigger -Action $action -Principal $principal -Settings $settings -Description $description | Out-Null
    } catch {
        Remove-Item -LiteralPath $installed
        throw
    }
    Write-Output "已安装 $taskName ($installed)"
}

function Get-GuardState([int]$ProcessId) {
    $p = Get-CimInstance Win32_Process -Filter "ProcessId=$ProcessId AND Name='ChatGPT.exe' AND SessionId=$session"
    if (!$p -or !$p.CommandLine -or $p.ExecutablePath -ne $appPath -or $p.CommandLine -match '(?:^|\s)--type=') { return }
    $parent = Get-CimInstance Win32_Process -Filter "ProcessId=$($p.ParentProcessId) AND Name='explorer.exe' AND SessionId=$session"
    $age = ((Get-Date) - $p.CreationDate).TotalSeconds
    $elevated = [GuardInfo]::Elevation($ProcessId)
    $package = [GuardInfo]::Family($ProcessId)
    $flag = $p.CommandLine -match '(?:^|\s)"?--do-not-de-elevate"?(?:\s|$)'
    $explorer = $parent -and $parent.ExecutablePath -eq "$env:windir\explorer.exe" -and $parent.CreationDate -le $p.CreationDate
    [pscustomobject]@{
        ProcessId=$ProcessId; Created=$p.CreationDate; Elevated=$elevated; PackageFamily=$package
        FromExplorer=$explorer; KeepElevation=$flag
        Candidate=($flag -and $explorer -and $elevated -eq 'No' -and $package -eq $family -and $age -ge 0 -and $age -lt 60)
    }
}

function Invoke-Guard {
    if ($Mode -eq 'Uninstall') { Set-GuardTask; return }
    $pkg = Get-AppxPackage -Name OpenAI.Codex | Where-Object PackageFamilyName -eq $family | Select-Object -First 1
    if (!$pkg) { throw '找不到当前用户安装的 OpenAI.Codex。' }
    $appPath = Join-Path $pkg.InstallLocation 'app\ChatGPT.exe'
    $aliasExists = Test-Path -LiteralPath $aliasPath
    if ($Mode -ne 'Check' -and !$aliasExists) { throw '请在 Windows 应用执行别名中启用 chatgpt-desktop.exe。' }
    if ($Mode -eq 'Install') { Set-GuardTask; return }
    if ($Mode -eq 'Run') { Write-GuardLog "$Task 触发" }

    if (!('GuardInfo' -as [type])) {
        Add-Type -TypeDefinition @"
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class GuardInfo {
    [DllImport("kernel32.dll")] static extern IntPtr OpenProcess(uint access, bool inherit, int id);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    [DllImport("advapi32.dll")] static extern bool OpenProcessToken(IntPtr h, uint access, out IntPtr token);
    [DllImport("advapi32.dll")] static extern bool GetTokenInformation(IntPtr t, int kind, out int result, int size, out int count);
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, ExactSpelling=true)]
    static extern int GetPackageFamilyName(IntPtr h, ref int length, StringBuilder buffer);
    public static string Family(int id) {
        IntPtr h=OpenProcess(0x1000,false,id);
        if(h==IntPtr.Zero) return "Unknown";
        try {
            int n=256;
            var buffer=new StringBuilder(n);
            int rc=GetPackageFamilyName(h,ref n,buffer);
            return rc==0 ? buffer.ToString() : "Unavailable ("+rc+")";
        } finally { CloseHandle(h); }
    }
    public static string Elevation(int id) {
        IntPtr h=OpenProcess(0x1000,false,id), t=IntPtr.Zero;
        if(h==IntPtr.Zero) return "Unknown";
        try {
            int value,count;
            if(!OpenProcessToken(h,8,out t) || !GetTokenInformation(t,20,out value,4,out count)) return "Unknown";
            return value==0 ? "No" : "Yes";
        } finally { if(t!=IntPtr.Zero) CloseHandle(t); CloseHandle(h); }
    }
}
"@
    }
    if ($Mode -eq 'Run' -and $Task -eq 'Guard') {
        $event = Get-WinEvent -LogName $channel -FilterXPath $query -MaxEvents 1
        $data = ([xml]$event.ToXml()).Event.EventData.Data
        $target = [int](($data | Where-Object Name -eq 'ProcessID').'#text')
        $state = Get-GuardState $target
        if (!$state.Candidate -or [math]::Abs(($state.Created - $event.TimeCreated).TotalSeconds) -gt 5) {
            Write-GuardLog "跳过 PID=$target，未匹配或已退出"
            return
        }
        $window = Get-Process -Id $target
        if ([math]::Abs(($window.StartTime - $state.Created).TotalSeconds) -gt 0.1) { return }
        Write-GuardLog "检测到可能的降权 PID=$target"
        $shell = New-Object -ComObject WScript.Shell
        $answer = $shell.Popup('检测到 ChatGPT 可能被降权。是否关闭这个新窗口并请求管理员重启？未完成的工作可能中断。',40,'ChatGPT Admin Guard',4+32+256)
        if ($answer -ne 6) { Write-GuardLog '已取消或超时'; return }
        $again = Get-GuardState $target
        if (!$again.Candidate -or $again.Created -ne $state.Created -or $window.HasExited) { Write-GuardLog '状态已改变，取消重启'; return }
        $window.Refresh()
        [void]$window.CloseMainWindow()
        if (!$window.WaitForExit(5000)) {
            [void]$shell.Popup('ChatGPT 仍在运行。请从托盘退出 ChatGPT，再点确定继续。',30,'ChatGPT Admin Guard',64)
            if (!$window.WaitForExit(3000)) { throw '实例仍在运行，已取消重启。' }
        }
    }
    $mains = @(Get-CimInstance Win32_Process -Filter "Name='ChatGPT.exe' AND SessionId=$session" | Where-Object {
        $_.ExecutablePath -eq $appPath -and $_.CommandLine -notmatch '(?:^|\s)--type='
    })
    if ($Mode -eq 'Check') {
        [pscustomobject]@{Version=$pkg.Version; AliasEnabled=$aliasExists; ShellAdmin=([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)} | Format-List
        foreach ($main in $mains) { Get-GuardState $main.ProcessId | Format-List }
        if (!$mains.Count) { Write-Output '未找到可读取的 ChatGPT 主进程。' }
        return
    }
    if ($mains.Count -and $Task -eq 'Launch') { Write-GuardLog 'Launch 跳过已有实例'; return }
    if ($mains.Count) { throw '已有实例，请保存工作并完全退出后重试。' }
    Start-Process -FilePath $aliasPath -Verb RunAs -ArgumentList '--do-not-de-elevate'
    Write-GuardLog "$Task 已请求管理员启动，实际权限请用 Check 核对"
}

try { Invoke-Guard } catch {
    if ($Mode -eq 'Run' -and (Test-Path -LiteralPath $folder)) { Write-GuardLog "$Task 失败 $($_.Exception.Message)" }
    throw
}
