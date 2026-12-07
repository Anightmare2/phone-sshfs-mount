<#
.SYNOPSIS
    注册 / 移除「断开手机挂载」资源管理器右键菜单项（HKCU，无需管理员）。

.DESCRIPTION
    为什么需要它：
      rclone 的 --network-mode 会把 WinFsp 卷伪装成网络驱动器，
      net use 能看到 \\server\<型号>，资源管理器也会显示「断开连接」。
      但 WinFsp.Np 不实现 NPCancelConnection —— 实测
      WNetCancelConnection2 返回 2250 ERROR_NOT_CONNECTED，点了完全没反应。
      因此保留网络盘形态（去掉 --network-mode 改固定盘会丢失删除能力，
      见 references/troubleshooting.md 8.2），另注册一个真正能卸载的菜单项。
      系统那个无效动词由 shell 动态生成，实测隐藏不掉，需在交付时明确告知用户。

    菜单项对「此电脑」里所有驱动器都会出现；点击后由
    PhoneMount.ps1 unmount -Drive 反查 devices.json，非手机盘静默忽略。

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File install_shell_menu.ps1
    powershell -NoProfile -ExecutionPolicy Bypass -File install_shell_menu.ps1 -Uninstall
#>
param([switch]$Uninstall)

$ErrorActionPreference = 'Stop'
$key = 'HKCU:\Software\Classes\Drive\shell\PhoneMountDisconnect'

if ($Uninstall) {
    if (Test-Path -LiteralPath $key) { Remove-Item -Path $key -Recurse -Force }
    Write-Host '已移除「断开手机挂载」右键菜单项。'
    return
}

$vbs = Join-Path $PSScriptRoot 'unmount_silent.vbs'
if (-not (Test-Path -LiteralPath $vbs)) { throw "缺少 unmount_silent.vbs: $vbs" }

if (-not (Test-Path -LiteralPath $key)) { $null = New-Item -Path $key -Force }
Set-Item -Path $key -Value '断开手机挂载(&D)'

$cmdKey = Join-Path $key 'command'
if (-not (Test-Path -LiteralPath $cmdKey)) { $null = New-Item -Path $cmdKey -Force }
$cmd = 'wscript.exe "' + $vbs + '" "%1"'
Set-Item -Path $cmdKey -Value $cmd

Write-Host '右键菜单已注册：'
Write-Host ('  显示文字 : ' + (Get-Item -LiteralPath $key).GetValue(''))
Write-Host ('  执行命令 : ' + (Get-Item -LiteralPath $cmdKey).GetValue(''))

# 通知 Explorer 刷新关联缓存，否则新菜单可能要重启资源管理器才出现
try {
    Add-Type -Namespace PhoneMount -Name ShellNotify -MemberDefinition @'
        [System.Runtime.InteropServices.DllImport("shell32.dll")]
        public static extern void SHChangeNotify(int eventId, uint flags, System.IntPtr item1, System.IntPtr item2);
'@
    [PhoneMount.ShellNotify]::SHChangeNotify(0x08000000, 0, [IntPtr]::Zero, [IntPtr]::Zero)
    Write-Host '已通知资源管理器刷新。'
} catch {
    Write-Warning '菜单已写入注册表；若未立即出现，重启资源管理器或注销一次即可。'
}
