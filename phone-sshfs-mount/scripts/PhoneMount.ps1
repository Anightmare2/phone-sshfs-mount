<#
.SYNOPSIS
    PhoneMount —— 把 Android 手机（Termux + SSH）挂载为 Windows 本地磁盘。

.DESCRIPTION
    多设备引擎。相比单挂载方案（SSHFS-Win 的 svc 模式），
    本引擎基于 rclone + WinFsp，每台手机一个独立进程、一个独立盘符，
    可同时挂载多台。

    设备识别：读取手机端 ~/.phone-id（由 setup_phone.sh 生成），
    缺失时回退到 SSH host key 指纹 —— 两者在 IP 变化后都保持稳定，
    因此换 IP / 重连 Wi-Fi 不会丢失盘符绑定。

    关键约束（已实测）：
      * rclone 无法解析含非 ASCII（中文）的路径 → 运行目录必须是纯 ASCII
      * rclone 的 key_file 只接受 PEM 编码私钥 → 需从 OpenSSH 格式转换
      * Windows 写文件需要 --vfs-cache-mode >= minimal
      * Android sdcardfs 权限 → 依赖 rclone 的 sftp 后端默认行为

.PARAMETER Action
    doctor   检查依赖（rclone / WinFsp / ssh / 密钥）
    setup    准备环境：装 rclone + WinFsp、生成密钥、打印手机端指引
    scan     扫描局域网，列出可发现的手机
    mount    挂载（-Device 指定，或 -All 挂载全部已登记设备）
    unmount  卸载（-Drive 按盘符断开 / -Device 指定 / -All 全部）
    status   查看当前挂载状态

.PARAMETER Device
    设备 ID 或名称（见 scan 输出）。

.PARAMETER HostIP
    直接指定手机 IP（跳过扫描）。仅在手机尚未登记时使用。

.PARAMETER Drive
    mount   ：指定挂载盘符，如 "Z:"（默认按设备登记自动分配）
    unmount ：按盘符反查设备并断开，供资源管理器右键菜单调用
              （菜单命令见 install_shell_menu.ps1）

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File PhoneMount.ps1 scan
    powershell -NoProfile -ExecutionPolicy Bypass -File PhoneMount.ps1 mount -All
#>
[CmdletBinding()]
param(
    [ValidateSet('doctor', 'setup', 'scan', 'mount', 'unmount', 'status', 'ensure', 'all')]
    [string]$Action = 'status',

    [string]$Device,
    [string]$HostIP,
    [string]$Drive,
    [switch]$All,
    [switch]$Force,

    # 外地远程模式：经 Tailscale subnet router 访问家中手机。
    # 传入时自动开启 Windows 客户端的 --accept-routes；不传（在家）自动关闭。
    # 手工强制外地用；日常入口一律用 -AutoMode。
    [switch]$RemoteMode,

    # ★ 自动网络模式（2026-11-12）：用户只需双击一次。
    #   先撤销 Tailscale 子网路由，从纯本地链路探活已登记手机的 SSH 端口：
    #     探得到 -> 在家，关路由走本地直连；
    #     探不到 -> 外地，自动拉起 Tailscale 服务/连接并开启子网路由。
    #   判定结果覆写 -RemoteMode；两个桌面 VBS 都只传这一个开关。
    [switch]$AutoMode
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# 脚本所在目录（在脚本顶层求值一次；函数内的 $MyInvocation 指向函数自身，为空）
$Script:ScriptRoot = Split-Path -Parent $PSCommandPath

# =====================================================================
#  常量
# =====================================================================
$Script:AppName = 'PhoneMount'
$Script:SshPort = 8022
$Script:RemotePath = '/storage/emulated/0'
$Script:TermuxUserFallback = 'probe'
$Script:DrivePool = @('Z', 'Y', 'X', 'W', 'V', 'U', 'T', 'S')

# Podroid（安卓上的 Alpine 虚拟机，免 root）
#   · host 端口 9922 -> guest 端口 22（Android 应用绑不了 <1024 的特权端口）
#   · SSH 服务是 Dropbear，不是 OpenSSH
#   · 挂载的是**虚拟机文件系统**，不是手机真实存储
#     手机真实存储只通过 9p 暴露了 Download 一个目录（/mnt/downloads）
$Script:PodroidPort = 9922
$Script:PodroidRemotePath = '/'

# =====================================================================
#  环境准备
# =====================================================================

function Write-Step {
    param([string]$Text)
    Write-Host "==> $Text" -ForegroundColor Cyan
}

function Write-Info {
    param([string]$Text)
    Write-Host ("    {0}" -f $Text) -ForegroundColor Gray -NoNewline:$false
}

function Write-Ok {
    param([string]$Text)
    Write-Host ("    [OK] {0}" -f $Text) -ForegroundColor Green -NoNewline:$false
}

function Write-Warn {
    param([string]$Text)
    Write-Host ("    [!] {0}" -f $Text) -ForegroundColor Yellow -NoNewline:$false
}

function Write-Err {
    param([string]$Text)
    Write-Host ("    [X] {0}" -f $Text) -ForegroundColor Red -NoNewline:$false
}
function Test-AsciiPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    foreach ($ch in $Path.ToCharArray()) {
        if ([int]$ch -gt 127) { return $false }
    }
    return $true
}

<#
  运行环境目录必须是纯 ASCII 路径 —— rclone 在解析含中文的
  key_file / known_hosts / config 路径时会报
  "The filename, directory name, or volume label syntax is incorrect"。
  因此按优先级找一个可用且纯 ASCII 的目录。
#>
function Get-DataDir {
    $candidates = @()

    if ($env:PHONE_MOUNT_HOME) { $candidates += $env:PHONE_MOUNT_HOME }

    # 脚本所在目录下的 .pmdata（独立发布包解压到纯 ASCII 目录时命中）
    if ($Script:ScriptRoot) { $candidates += (Join-Path $Script:ScriptRoot '.pmdata') }

    $candidates += (Join-Path $env:LOCALAPPDATA 'PhoneMount')
    $candidates += 'C:\ProgramData\PhoneMount'
    $candidates += (Join-Path $env:SystemDrive 'PhoneMount')

    foreach ($c in $candidates) {
        if (-not (Test-AsciiPath $c)) { continue }
        try {
            if (-not (Test-Path $c)) {
                New-Item -ItemType Directory -Path $c -Force -ErrorAction Stop | Out-Null
            }
            # 真正试写一次，确认可写（不只看 Test-Path）
            $probe = Join-Path $c '.wtest'
            [System.IO.File]::WriteAllText($probe, 'x')
            Remove-Item $probe -Force -ErrorAction SilentlyContinue
            return $c
        } catch {
            continue
        }
    }
    throw '找不到可用的纯 ASCII 运行目录。请设置环境变量 PHONE_MOUNT_HOME 指向纯 ASCII 路径，例如 C:\PhoneMount'
}

function Get-ScriptRoot {
    return $Script:ScriptRoot
}

function Get-DataPaths {
    $dir = Get-DataDir
    return [pscustomobject]@{
        Dir      = $dir
        Conf     = Join-Path $dir 'rclone.conf'
        Registry = Join-Path $dir 'devices.json'
        KeyDir   = Join-Path $dir 'keys'
        KeyFile  = Join-Path (Join-Path $dir 'keys') 'id_ed25519'
        LogDir   = Join-Path $dir 'logs'
    }
}

function Initialize-Paths {
    $p = Get-DataPaths
    foreach ($d in @($p.Dir, $p.KeyDir, $p.LogDir)) {
        if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    }
    return $p
}

# ---------------------------------------------------------------- 找工具
function Get-RclonePath {
    $cmd = Get-Command rclone -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }

    $root = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages'
    if (Test-Path $root) {
        $hit = Get-ChildItem $root -Filter 'rclone.exe' -Recurse -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($hit) { return $hit.FullName }
    }

    # 独立发布包里可能直接附带 rclone.exe
    $local = Join-Path (Get-ScriptRoot) 'rclone.exe'
    if (Test-Path $local) { return $local }

    return $null
}

function Get-SshPath {
    $cmd = Get-Command ssh -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $p = Join-Path $env:SystemRoot 'System32\OpenSSH\ssh.exe'
    if (Test-Path $p) { return $p }
    return $null
}

function Test-WinFsp {
    $cands = @(
        (Join-Path ${env:ProgramFiles(x86)} 'WinFsp'),
        (Join-Path $env:ProgramFiles 'WinFsp')
    )
    foreach ($c in $cands) {
        if ($c -and (Test-Path $c)) { return $true }
    }
    $svc = Get-Service -Name 'WinFsp.Launcher' -ErrorAction SilentlyContinue
    if ($svc) { return $true }
    return $false
}

# =====================================================================
#  设备登记表（持久化设备 ↔ 盘符 绑定）
# =====================================================================

function Get-Registry {
    $p = Initialize-Paths
    if (Test-Path $p.Registry) {
        try {
            $raw = [System.IO.File]::ReadAllText($p.Registry)
            if ($raw.Trim()) {
                $obj = $raw | ConvertFrom-Json
                # 结构校验：devices 必须是对象；旧版本可能把设备挂到了顶层
                if (-not $obj.devices) {
                    $obj | Add-Member -NotePropertyName 'devices' -NotePropertyValue ([pscustomobject]@{}) -Force
                }
                # 把散落在顶层的设备（历史坏数据）收拢回 devices
                $stray = @($obj.PSObject.Properties | Where-Object {
                    $_.Name -notin @('version', 'devices') -and $_.Value -and $_.Value.id
                })
                foreach ($s in $stray) {
                    if (-not ($obj.devices.PSObject.Properties.Name -contains $s.Name)) {
                        $obj.devices | Add-Member -NotePropertyName $s.Name -NotePropertyValue $s.Value -Force
                    }
                    $obj.PSObject.Properties.Remove($s.Name)
                }
                return $obj
            }
        } catch {
            Write-Warn "设备登记表损坏，将重建: $($_.Exception.Message)"
        }
    }
    return [pscustomobject]@{ version = 1; devices = ([pscustomobject]@{}) }
}

function Save-Registry {
    param($Registry)
    $p = Initialize-Paths
    $json = $Registry | ConvertTo-Json -Depth 6
    [System.IO.File]::WriteAllText($p.Registry, $json, (New-Object System.Text.UTF8Encoding $false))
}

function Get-DeviceEntry {
    param($Registry, [string]$Id)
    if (-not $Id) { return $null }
    if ($Registry.devices.PSObject.Properties.Name -contains $Id) {
        return $Registry.devices.$Id
    }
    return $null
}

# =====================================================================
#  SSH 探测
# =====================================================================

function Get-SshAuthStatus {
    <#
      诊断某台设备的 SSH 认证状态。

      返回三态：
        'ok'          —— 公钥认证通过
        'denied'      —— 端口通、但公钥未授权（需要在手机上写入公钥）
        'unreachable' —— 端口不通 / 连接超时（手机离线或 sshd 未启动）

      这三态对用户排障的意义完全不同，必须区分开：
      'denied' 是"少一步配置"，'unreachable' 是"设备没连上"。
    #>
    param([string]$TargetHost, [int]$Port = 8022, [int]$TimeoutSec = 8)

    $ssh = Get-SshPath
    if (-not $ssh) { return 'unreachable' }

    $key = (Initialize-Paths).KeyFile
    $keyArgs = @()
    if (Test-Path $key) { $keyArgs = @('-i', $key) }

    $args = @('-n', '-p', $Port) + $keyArgs + @(
        '-o', 'BatchMode=yes',
        '-o', 'NumberOfPasswordPrompts=0',
        '-o', 'PreferredAuthentications=publickey',
        '-o', "ConnectTimeout=$TimeoutSec",
        '-o', 'StrictHostKeyChecking=no',
        '-o', 'UserKnownHostsFile=NUL',
        "probe@$TargetHost",
        'true'
    )

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $ssh
    $psi.Arguments = ($args | ForEach-Object {
            if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ }
        }) -join ' '
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true

    try {
        $proc = [System.Diagnostics.Process]::Start($psi)
    } catch {
        return 'unreachable'
    }
    $stdout = $proc.StandardOutput.ReadToEnd()
    $stderr = $proc.StandardError.ReadToEnd()
    [void]$proc.WaitForExit($TimeoutSec * 1000 + 4000)
    if (-not $proc.HasExited) {
        try { $proc.Kill() } catch { }
        return 'unreachable'
    }
    if ($proc.ExitCode -eq 0) { return 'ok' }
    if ($stderr -match 'Permission denied|Authentication failed|publickey') { return 'denied' }
    return 'unreachable'
}

function Invoke-Ssh {
    <#  在手机上执行命令，返回输出文本。失败返回 $null。 #>
    param(
        [string]$TargetHost,
        [string]$Command,
        [string]$User = 'probe',
        [int]$Port = 8022,
        [int]$TimeoutSec = 8
    )
    $ssh = Get-SshPath
    if (-not $ssh) { return $null }

    $key = (Initialize-Paths).KeyFile
    $keyArgs = @()
    if (Test-Path $key) { $keyArgs = @('-i', $key) }

    $args = @(
        '-n', '-p', $Port
    ) + $keyArgs + @(
        '-o', 'BatchMode=yes',
        '-o', 'NumberOfPasswordPrompts=0',
        '-o', 'PreferredAuthentications=publickey',
        '-o', "ConnectTimeout=$TimeoutSec",
        '-o', 'StrictHostKeyChecking=no',
        '-o', 'UserKnownHostsFile=NUL',
        "$User@$TargetHost",
        $Command
    )

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $ssh
    $psi.Arguments = ($args | ForEach-Object {
            if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ }
        }) -join ' '
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true

    try {
        $proc = [System.Diagnostics.Process]::Start($psi)
    } catch {
        return $null
    }
    $stdout = $proc.StandardOutput.ReadToEnd()
    # 注意：PowerShell 中裸方法调用会把返回值写进输出流。
    # WaitForExit 返回 bool，必须用 [void] 吞掉，否则污染函数返回值。
    [void]$proc.WaitForExit($TimeoutSec * 1000 + 4000)
    if (-not $proc.HasExited) {
        try { $proc.Kill() } catch { }
        return $null
    }
    if ($proc.ExitCode -ne 0) { return $null }
    return $stdout
}



function Get-PhoneHostKey {
    <#
      读取手机的 SSH host 公钥。

      为什么不直接用 ssh-keyscan：Windows 自带的 ssh-keyscan 与
      Termux 的 OpenSSH 10.6 在 KEX 协商上不兼容，报
      "choose_kex: unsupported KEX method sntrup761x25519-sha512@openssh.com"，
      静默返回空。而 SSH 登录本身是通的，直接到手机上读公钥文件更可靠。

      返回 "ssh-ed25519 AAAA..." 形式的原始串（rclone host_keys 需要）。
    #>
    param([string]$TargetHost, [int]$Port = 8022, [string]$User = 'probe')

    $cmd = 'cat /data/data/com.termux/files/usr/etc/ssh/ssh_host_ed25519_key.pub 2>/dev/null || ' +
           'cat $PREFIX/etc/ssh/ssh_host_ed25519_key.pub 2>/dev/null'
    $raw = Invoke-Ssh -TargetHost $TargetHost -Port $Port -User $User -Command $cmd
    if (-not ($raw -is [string])) { return $null }

    foreach ($line in ($raw -split "`r?`n")) {
        $l = $line.Trim()
        if (-not $l -or $l.StartsWith('#')) { continue }
        $parts = $l -split '\s+'
        if ($parts.Count -ge 2 -and $parts[0] -eq 'ssh-ed25519') {
            return "$($parts[0]) $($parts[1])"
        }
    }
    return $null
}

function Get-TermuxUser {
    <#
      探测手机的 Termux 用户名（形如 u0_aXXX）。

      为什么要探测而不是写死：
      Termux 的 Android uid（u0_aXXX）每台设备、每次重装都可能不同，
      写死用户名会导致换一台手机就认证失败（表现为
      "Permission denied (publickey)"）。
      Termux 的 sshd 不校验用户名、只校验公钥，所以用任意用户名
      都能连上 —— 于是可以先用任意用户连进去，再执行 id -un
      拿到真实用户名。
    #>
    param([string]$TargetHost, [int]$Port = 8022)

    $raw = Invoke-Ssh -TargetHost $TargetHost -Port $Port -User 'probe' -Command 'id -un 2>/dev/null'
    if ($raw -is [string]) {
        $u = $raw.Trim()
        if ($u -match '^u0_a\d+$') { return $u }
    }
    return $null
}

function Get-PodroidIdentity {
    <#
      识别 Podroid 虚拟机节点。

      Podroid 与 Termux 是**两种不同的设备类型**，不能混为一谈：

        | 维度        | Termux                    | Podroid                      |
        |-------------|---------------------------|------------------------------|
        | SSH 端口    | 8022                      | 9922（host 侧转发到 guest 22）|
        | 用户名      | u0_aXXX（每机不同）        | root（固定）                 |
        | SSH 实现    | OpenSSH                   | Dropbear                    |
        | 暴露的内容  | 手机真实存储 /storage/emulated/0 | 虚拟机文件系统（Alpine + 持久盘）|
        | 认证        | 公钥                      | 公钥（装到 /root/.ssh/authorized_keys）|

      为什么单独写一个函数：
      Get-PhoneIdentity 里有一处硬性校验 `用户名必须匹配 ^u0_a\d+$`，
      Podroid 的 root 会被判成"不是手机节点"直接丢弃。

      稳定 ID 用 host key 指纹 —— Podroid 的 dropbear 主机密钥在
      持久化 overlay 里（/etc/dropbear/），VM 重启不换。
    #>
    param([string]$TargetHost, [int]$Port = 9922)

    $SEP = '###PHONEMOUNT_SPLIT###'
    $cmd = @(
        'echo "###U###$(id -un 2>/dev/null)"',
        'echo "###K###$(cat /etc/dropbear/dropbear_ed25519_host_key.pub 2>/dev/null | cut -d" " -f1,2)"',
        'echo "###V###$(cat /etc/alpine-release 2>/dev/null)"'
    ) -join '; '

    $raw = Invoke-Ssh -TargetHost $TargetHost -Port $Port -User 'root' -Command $cmd
    if (-not ($raw -is [string]) -or -not $raw.Trim()) { return $null }

    $sec = @{}
    $cur = $null
    foreach ($line in ($raw -split "`r?`n")) {
        if ($line -match '^###(U|K|V)###(.*)$') {
            $cur = $Matches[1]; $sec[$cur] = $Matches[2]; continue
        }
        if ($cur) { $sec[$cur] = ($sec[$cur] + "`n" + $line).Trim() }
    }
    foreach ($k in @('U','K','V')) { if (-not $sec.ContainsKey($k)) { $sec[$k] = '' } }

    if ($sec['U'].Trim() -ne 'root') { return $null }

    $hostKey = ''
    foreach ($line in ($sec['K'] -split "`r?`n")) {
        $l = $line.Trim(); if (-not $l) { continue }
        $parts = $l -split '\s+'
        if ($parts.Count -ge 2 -and $parts[0] -eq 'ssh-ed25519') {
            $hostKey = "$($parts[0]) $($parts[1])"; break
        }
    }
    if (-not $hostKey) { return $null }

    $keyPart = ($hostKey -split '\s+')[1]
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $hash = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($keyPart))
    $fp = 'SHA256:' + [System.BitConverter]::ToString($hash).Replace('-', '').Substring(0, 32).ToLower()

    $alpine = $sec['V'].Trim()
    $model = 'Podroid'
    if ($alpine) { $model = "Podroid-Alpine$alpine" }

    return [pscustomobject]@{
        Id              = 'pd-' + $fp.Substring(7, 16)
        User            = 'root'
        Model           = $model
        Fingerprint     = $fp
        HostKeyMaterial = $hostKey
        Source          = 'podroid'
        Kind            = 'podroid'
    }
}

function Get-PhoneIdentity {
    <#
      识别手机身份。返回 $null 表示"这台机器不是可用的手机节点"。

      两级策略:
        1. host key 公钥 —— 免密即可读到，用于确认设备在线
        2. ~/.phone-id   —— setup_phone.sh 生成，含稳定随机 ID（首选）
      用户名一律实时探测（Termux uid 因设备而异）。

      性能: 早期版本串行发 3~4 次 SSH（探测用户名 → 读 host key →
      读 phone-id → 读 model），每次握手约 0.6~0.8 秒，总耗时 3 秒上下。
      现在合并成**一次** SSH 会话，用分隔符标记各段落，耗时降到 1/3。
    #>
    param([string]$TargetHost, [int]$Port = 8022)

    # 一次会话取回全部信息。分隔符用不太可能出现在输出里的字符组合。
    $SEP = '###PHONEMOUNT_SPLIT###'
    $cmd = @(
        'echo "###U###$(id -un 2>/dev/null)"',
        'echo "###K###$(cat /data/data/com.termux/files/usr/etc/ssh/ssh_host_ed25519_key.pub 2>/dev/null | cut -d" " -f1,2)"',
        'echo "###I###"',
        'cat $HOME/.phone-id 2>/dev/null',
        'echo "###M###$(getprop ro.product.model 2>/dev/null)"'
    ) -join '; '

    $raw = Invoke-Ssh -TargetHost $TargetHost -Port $Port -User 'probe' -Command $cmd
    if (-not ($raw -is [string]) -or -not $raw.Trim()) { return $null }

    # 解析分段
    $sec = @{}
    $cur = $null
    foreach ($line in ($raw -split "`r?`n")) {
        if ($line -match '^###(U|K|I|M)###(.*)$') {
            $cur = $Matches[1]
            $sec[$cur] = $Matches[2]
            continue
        }
        if ($cur) { $sec[$cur] = ($sec[$cur] + "`n" + $line).Trim() }
    }
    foreach ($k in @('U','K','I','M')) { if (-not $sec.ContainsKey($k)) { $sec[$k] = '' } }

    # 真实用户名：Termux uid 形如 u0_aXXX
    $termuxUser = $sec['U'].Trim()
    if ($termuxUser -notmatch '^u0_a\d+$') { return $null }

    # host key 公钥
    $hostKey = ''
    foreach ($line in ($sec['K'] -split "`r?`n")) {
        $l = $line.Trim()
        if (-not $l) { continue }
        $parts = $l -split '\s+'
        if ($parts.Count -ge 2 -and $parts[0] -eq 'ssh-ed25519') {
            $hostKey = "$($parts[0]) $($parts[1])"
            break
        }
    }
    if (-not $hostKey) { return $null }

    # 指纹：host key base64 的 SHA256 前 16 字节十六进制
    $keyPart = ($hostKey -split '\s+')[1]
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $hash = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($keyPart))
    $fp = 'SHA256:' + [System.BitConverter]::ToString($hash).Replace('-', '').Substring(0, 32).ToLower()

    # 优先用 ~/.phone-id（setup_phone.sh 生成，含稳定随机 ID）
    $map = @{}
    foreach ($line in ($sec['I'] -split "`r?`n")) {
        if ($line -match '^\s*([A-Za-z_]+)\s*=\s*(.+?)\s*$') {
            $map[$Matches[1].ToLower()] = $Matches[2]
        }
    }
    if ($map.ContainsKey('id') -and $map['id']) {
        return [pscustomobject]@{
            Id            = $map['id']
            User          = $(if ($map.ContainsKey('user') -and $map['user']) { $map['user'] } else { $termuxUser })
            Model         = $(if ($map.ContainsKey('model')) { $map['model'] } else { 'Android Phone' })
            Fingerprint  = $(if ($map.ContainsKey('fp')) { $map['fp'] } else { $fp })
            HostKeyMaterial = $hostKey
            Source        = 'phone-id'
            Kind          = 'termux'
        }
    }

    # 回退：用 host key 指纹做稳定 ID（重装系统才会变）
    $model = $sec['M'].Trim()
    return [pscustomobject]@{
        Id            = 'fp-' + $fp.Substring(7, 16)
        User          = $termuxUser
        Model         = $(if ($model) { $model } else { 'Android Phone' })
        Fingerprint   = $fp
        HostKeyMaterial = $hostKey
        Source        = 'hostkey'
        Kind          = 'termux'
    }
}

# =====================================================================
#  网络扫描
# =====================================================================

function Get-LocalIPv4 {
    $ips = @()
    try {
        $adapters = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction Stop |
            Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' }
        $ips = $adapters | ForEach-Object { $_.IPAddress }
    } catch {
        $raw = & ipconfig 2>$null
        foreach ($line in $raw) {
            if ($line -match 'IPv4[^:]*:\s*(\d+\.\d+\.\d+\.\d+)') { $ips += $Matches[1] }
        }
    }
    return $ips | Select-Object -Unique
}

function Get-ScanTargets {
    <#
      生成候选 IP 列表。
      - 给了 -HostIP：只探这些地址（显式指定就是「我知道手机在哪」）
      - -HomeSubnet：从 devices.json 登记的家里 IP 推断 /24 并扫描。
        ★ 外地必须走这个分支 —— Get-LocalIPv4 返回的是酒店网段，
          直接扫本机 /24 会扫错地方，永远找不到家里的手机。
      - 都没给：扫本机所在 /24（在家用）
    #>
    param([string]$ExplicitHost, [switch]$HomeSubnet, $Registry)
    $targets = @()

    if ($ExplicitHost) {
        # 显式指定时只探这些目标，**不要**再并入网段扫描。
        # 支持逗号/分号分隔多个 IP —— 远程（Tailscale /32 路由）场景下
        # 全网段扫描扫不到，改为按 devices.json 里登记的地址直连。
        # 传单个 IP 时行为与旧版完全一致。
        $explicit = @()
        foreach ($h in ($ExplicitHost -split '[,;]')) {
            $h = $h.Trim()
            if ($h) { $explicit += $h }
        }
        return @($explicit | Select-Object -Unique)
    }

    if ($HomeSubnet) {
        # 家里网段不能从本机 IP 推断（人在外地时那是酒店网段）。
        # 从登记表里已登记的 host 取前三段，通常就是 192.168.1。
        $prefixes = @()
        if ($Registry -and $Registry.devices) {
            foreach ($prop in $Registry.devices.PSObject.Properties) {
                $h = $prop.Value.host
                if ($h -match '^(\d{1,3}\.\d{1,3}\.\d{1,3})\.\d{1,3}$') {
                    $prefixes += $Matches[1]
                }
            }
        }
        foreach ($pre in ($prefixes | Select-Object -Unique)) {
            for ($i = 1; $i -le 254; $i++) { $targets += "$pre.$i" }
        }
        if ($targets.Count -gt 0) { return @($targets | Select-Object -Unique) }
        # 登记表为空/格式异常时退回本机 /24，至少不报错
        Write-Warn '登记表里没有可用的家里 IP，退回扫本机网段'
    }

    foreach ($ip in (Get-LocalIPv4)) {
        $parts = $ip.Split('.')
        if ($parts.Count -lt 4) { continue }
        for ($i = 1; $i -le 254; $i++) {
            $cand = "$($parts[0]).$($parts[1]).$($parts[2]).$i"
            if ($cand -ne $ip) { $targets += $cand }
        }
    }
    return $targets | Select-Object -Unique
}

function Test-TcpPort {
    <#
      并发探测一批 IP 的指定端口，返回开放端口的 IP。

      实现要点（踩坑记录）：
      不能"发起连接 → 固定睡 N 毫秒 → 统一看 Connected"。
      ConnectAsync 是异步的，睡眠窗口不够时慢响应的目标还没完成握手，
      Connected 仍是 false → 真实在线的设备被漏掉（实测同一次运行
      独立调用探到 2 个、子进程里只探到 1 个）。
      正确做法：等所有任务真正结束（带超时），再逐个看结果。
    #>
    # ★ 超时 2500→6000ms（2026-11-22）：在家扫 /24 共 506 个地址时，
    #   并发量大 + Podroid dropbear(Alpine VM) 首包慢，2500ms 会把在线的
    #   Podroid 漏判成离线（实测新机 .11 显式扫秒出、全段扫却 0 台）。
    param([string[]]$Targets, [int]$Port = 8022, [int]$TimeoutMs = 6000)

    $open = New-Object System.Collections.Generic.List[string]
    $entries = New-Object System.Collections.Generic.List[object]

    foreach ($t in $Targets) {
        try {
            $client = New-Object System.Net.Sockets.TcpClient
            $task = $client.ConnectAsync($t, $Port)
            $entries.Add([pscustomobject]@{ IP = $t; Client = $client; Task = $task })
        } catch { }
    }

    # 等所有连接任务真正结束（成功或失败），而不是睡固定时间
    $all = $entries | ForEach-Object { $_.Task }
    if ($all -and $all.Count -gt 0) {
        try {
            # WaitAll 返回 bool，裸调用会把 False 写进输出流，污染函数返回值
            [void][System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]$all, $TimeoutMs)
        } catch { }
    }

    foreach ($entry in $entries) {
        # 任务已完成且连接建立 → 端口开放
        if ($entry.Task.IsCompleted -and $entry.Client.Connected) {
            $open.Add($entry.IP)
        }
        try { $entry.Client.Close() } catch { }
    }
    return $open
}

function Find-Phones {
    <#
      扫描并识别所有在线节点。

      同时探测两类端口：
        · 8022 → Termux（暴露手机真实存储 /storage/emulated/0）
        · 9922 → Podroid（暴露虚拟机文件系统 + 9p 共享的 Downloads）

      两类节点走不同的识别函数（Get-PhoneIdentity / Get-PodroidIdentity），
      因为用户名规则、host key 路径、返回内容都不一样。
    #>
    param([string]$ExplicitHost, [switch]$HomeSubnet, $Registry)
    Write-Step '扫描局域网中的手机'

    $targets = Get-ScanTargets -ExplicitHost $ExplicitHost -HomeSubnet:$HomeSubnet -Registry $Registry
    Write-Info "探测 $($targets.Count) 个地址的 SSH 端口 $Script:SshPort / $Script:PodroidPort ..."

    $openTermux = Test-TcpPort -Targets $targets -Port $Script:SshPort
    $openPodroid = Test-TcpPort -Targets $targets -Port $Script:PodroidPort
    Write-Info "$($openTermux.Count) 个 Termux 端口开放, $($openPodroid.Count) 个 Podroid 端口开放"

    $found = @()
    $pending = @()

    foreach ($ip in $openTermux) {
        $identity = Get-PhoneIdentity -TargetHost $ip -Port $Script:SshPort
        if ($identity) {
            $found += [pscustomobject]@{
                Id              = $identity.Id
                Host            = $ip
                User            = $identity.User
                Model           = $identity.Model
                Fingerprint     = $identity.Fingerprint
                HostKeyMaterial = $identity.HostKeyMaterial
                Source          = $identity.Source
                Kind            = 'termux'
                Port            = $Script:SshPort
                RemotePath      = $Script:RemotePath
            }
        } else {
            # 端口开着但认不出来。用认证状态区分两种情况：
            #   denied     → 设备在跑 sshd，只是没写入本机公钥（少一步配置）
            #   unreachable→ 连接被拒/超时，可能是 Termux sshd 未起或密钥不匹配
            $status = Get-SshAuthStatus -TargetHost $ip -Port $Script:SshPort
            $pending += [pscustomobject]@{ Host = $ip; Status = $status; Kind = 'termux' }
        }
    }

    foreach ($ip in $openPodroid) {
        $identity = Get-PodroidIdentity -TargetHost $ip -Port $Script:PodroidPort
        if ($identity) {
            $found += [pscustomobject]@{
                Id              = $identity.Id
                Host            = $ip
                User            = $identity.User
                Model           = $identity.Model
                Fingerprint     = $identity.Fingerprint
                HostKeyMaterial = $identity.HostKeyMaterial
                Source          = $identity.Source
                Kind            = 'podroid'
                Port            = $Script:PodroidPort
                RemotePath      = $Script:PodroidRemotePath
            }
        } else {
            $status = Get-SshAuthStatus -TargetHost $ip -Port $Script:PodroidPort
            $pending += [pscustomobject]@{ Host = $ip; Status = $status; Kind = 'podroid' }
        }
    }

    $script:PendingDevices = $pending
    return $found
}

# =====================================================================
#  密钥准备
# =====================================================================

function Initialize-Keys {
    <#  确保运行目录里有可供 rclone 使用的私钥。 #>
    $p = Initialize-Paths
    $sshKey = Join-Path $env:USERPROFILE '.ssh\id_ed25519'

    if (-not (Test-Path $sshKey)) {
        Write-Step '生成 SSH 密钥对'
        $ssh = Get-SshPath
        if (-not $ssh) { throw '找不到 ssh 客户端，无法生成密钥' }
        & $ssh -t ed25519 -f $sshKey -N '""' -q 2>&1 | Out-Null
        if (-not (Test-Path $sshKey)) { throw 'SSH 密钥生成失败' }
        Write-Ok "已生成 $sshKey"
    }

    if (-not (Test-Path $p.KeyFile)) {
        # rclone 的 key_file 需要 PEM 编码；从 OpenSSH 格式转换。
        $pem = "$($p.KeyFile).pem"
        Copy-Item $sshKey $pem -Force
        $sshKeygen = Get-Command ssh-keygen -ErrorAction SilentlyContinue
        if ($sshKeygen) {
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $sshKeygen.Source
            $psi.Arguments = "-p -m PEM -f `"$pem`" -P `"`""
            $psi.UseShellExecute = $false
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.CreateNoWindow = $true
            try {
                $proc = [System.Diagnostics.Process]::Start($psi)
                [void]$proc.WaitForExit(15000)
                if (-not $proc.HasExited) { try { $proc.Kill() } catch { } }
            } catch { }
        }
        # PEM 转换失败时退回原文件：ed25519 有时也能被 rclone 接受
        if (Test-Path $pem) {
            $head = (Get-Content $pem -TotalCount 1 -ErrorAction SilentlyContinue)
            if ($head -match 'BEGIN') { Move-Item $pem $p.KeyFile -Force }
            else { Remove-Item $pem -Force -ErrorAction SilentlyContinue; Copy-Item $sshKey $p.KeyFile -Force }
        } else {
            Copy-Item $sshKey $p.KeyFile -Force
        }
    }

    # 限制私钥权限
    try {
        & icacls $p.KeyFile /inheritance:r /grant:r "$($env:USERNAME):(F)" 2>&1 | Out-Null
    } catch { }

    return $p.KeyFile
}

function Get-PublicKey {
    $sshKey = Join-Path $env:USERPROFILE '.ssh\id_ed25519'
    $pub = "$sshKey.pub"
    if (Test-Path $pub) { return ([System.IO.File]::ReadAllText($pub)).Trim() }
    return $null
}

# =====================================================================
#  rclone 配置
# =====================================================================

function Write-RcloneConfig {
    <#  依据登记表重写 rclone.conf（每台手机一个 remote 段）。 #>
    param($Registry, $Paths)
    $sb = New-Object System.Text.StringBuilder
    foreach ($prop in $Registry.devices.PSObject.Properties) {
        $d = $prop.Value
        if (-not $d.host) { continue }
        $name = "ph_$($d.id)"
        [void]$sb.AppendLine("[$name]")
        [void]$sb.AppendLine('type = sftp')
        [void]$sb.AppendLine("host = $($d.host)")
        [void]$sb.AppendLine("user = $($d.user)")
        [void]$sb.AppendLine("port = $($d.port)")
        [void]$sb.AppendLine("key_file = $($Paths.KeyFile)")
        if ($d.hostkey) { [void]$sb.AppendLine("host_keys = $($d.hostkey)") }
        # Dropbear（Podroid）不认 shell_type=unix 会导致 md5sum 校验失败，
        # 但 rclone 的 sftp 后端默认就能用；这里显式写上以免以后被改坏。
        [void]$sb.AppendLine('shell_type = unix')
        [void]$sb.AppendLine('md5sum_command = md5sum')
        [void]$sb.AppendLine('')
    }
    [System.IO.File]::WriteAllText($Paths.Conf, $sb.ToString(), (New-Object System.Text.UTF8Encoding $false))
}



# =====================================================================
#  盘符分配
# =====================================================================

function Get-UsedDriveLetters {
    <#
      收集已被占用的盘符。
      排除项：
        · 本工具自己挂载的盘符（由设备登记表管理，可复用）
        · rclone 之外的其他映射盘
      ExcludeDeviceId：正在分配盘符的设备（它的旧盘符可以复用）。
    #>
    param([string]$ExcludeDeviceId = '')

    $used = @{}

    foreach ($proc in (Get-CimInstance Win32_Process -Filter "Name='rclone.exe'" -ErrorAction SilentlyContinue)) {
        if ($proc.CommandLine -notmatch 'ph_[A-Za-z0-9_-]+' -and $proc.CommandLine -match '\s([A-Z]):') {
            $used[$Matches[1]] = $true
        }
    }

    try {
        foreach ($d in (Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue)) {
            if ($d.Name -notmatch '^[A-Z]$') { continue }
            # 物理光驱（CDROM）不可用
            if ($d.Free -eq $null -and -not (Test-Path "$($d.Name):\")) {
                $used[$d.Name] = $true
            }
        }
    } catch { }

    # 已被本工具登记给其他设备的盘符
    $registry = Get-Registry
    foreach ($prop in $registry.devices.PSObject.Properties) {
        $d = $prop.Value
        if ($d.drive -and $d.id -ne $ExcludeDeviceId) {
            $used[$d.drive.TrimEnd(':')] = $true
        }
    }
    return $used
}

function Allocate-Drive {
    param($Registry, [string]$DeviceId)
    $existing = Get-DeviceEntry -Registry $Registry -Id $DeviceId
    if ($existing -and $existing.drive) { return $existing.drive }

    $used = Get-UsedDriveLetters -ExcludeDeviceId $DeviceId
    foreach ($letter in $Script:DrivePool) {
        if (-not $used.ContainsKey($letter)) { return "$letter`:" }
    }
    throw '没有空闲盘符可用'
}

# =====================================================================
#  挂载
# =====================================================================

function Clear-DuplicateEnvVars {
    <#
      Windows 环境变量名不区分大小写，但进程环境块可能同时含
      HTTP_PROXY 与 http_proxy。Start-Process 会把环境装进
      大小写不敏感的字典，遇到重复键直接抛
      "已添加项。字典中的关键字:..." 异常。挂载前先清理。
    #>
    $vars = [System.Environment]::GetEnvironmentVariables('Process')
    $groups = @{}
    foreach ($k in $vars.Keys) {
        $lk = $k.ToString().ToLowerInvariant()
        if (-not $groups.ContainsKey($lk)) { $groups[$lk] = @() }
        $groups[$lk] += $k
    }
    foreach ($lk in $groups.Keys) {
        $group = $groups[$lk]
        if ($group.Count -lt 2) { continue }
        # 保留有非空值的那一个
        $keep = $null
        foreach ($k in $group) {
            $v = [System.Environment]::GetEnvironmentVariable($k, 'Process')
            if (-not [string]::IsNullOrEmpty($v)) { $keep = $k; break }
        }
        if (-not $keep) { $keep = $group[0] }
        foreach ($k in $group) {
            if ($k -ne $keep) {
                [System.Environment]::SetEnvironmentVariable($k, $null, 'Process')
            }
        }
    }
}

function Start-RcloneMount {
    <#
      启动一个 rclone mount 进程。

      关键约束（实测）：
        rclone 的 --network-mode 挂载依附于启动进程的生命周期 ——
        父进程退出，挂载盘符立刻消失。所以必须用 Start-Process
        让 rclone 成为独立进程（而非当前会话的子进程）。

      实现要点：
        1. 参数写成 .ps1 文件再 powershell -File 执行 —— 直接用
           powershell -Command 会在 cmd/PowerShell 传参时把引号和
           反斜杠转义掉（\sshfs.kr 这类 UNC 前缀会被破坏）。
        2. -ArgumentList 必须是单个整串；拆成数组会把
           "--vfs-cache-mode minimal" 拆成两个 argv，rclone 拒绝。
        3. 启动前清理重复的环境变量键（大小写不敏感字典会抛
           "已添加项。字典中的关键字:..." 异常）。
        4. ★ 无窗口启动（2026-11-10）：必须给 Win32_Process.Create 传
           ProcessStartupInformation —— ShowWindow=0 (SW_HIDE) +
           CreateFlags=8 (DETACHED_PROCESS)。rclone 是控制台程序，
           不加这个参数时 Windows 会为它新建一个可见控制台窗口
           （Win11 上由 WindowsTerminal.exe 承载，任务栏里能看到），
           用户关掉那个窗口 -> 控制台发 CTRL_CLOSE_EVENT -> rclone
           被杀 -> 盘符立刻消失。DETACHED_PROCESS 让它彻底没有控制台，
           既不可见，也不会被任何终端窗口的关闭连带杀掉。
           注意：CREATE_NO_WINDOW (0x08000000) 传给 WMI 会返回
           ReturnValue=21（无效参数），不能用；只有 ShowWindow +
           DETACHED_PROCESS 这个组合实测有效。
    #>
    param(
        [string]$RcloneExe,
        [string]$RemoteName,
        [string]$RemotePath,
        [string]$DriveLetter,
        [string]$VolName,
        [string]$ConfPath,
        [string]$LogFile
    )

    Clear-DuplicateEnvVars

    # 用字符串插值而非 -f 格式化：-f 与续行符组合容易踩到
    # "格式字符串未展开" 的坑（会原样输出 {0} {1}）。
    #
    # 引号处理是这里最容易出错的地方：
    #   · --volname 可能含空格（机型名如 "your-phone-model"），不引号化会被
    #     拆成多个 argv，rclone 把 "Mi" 当 remote 名 → 整条命令失败
    #   · Start-Process -ArgumentList 传数组时，PS 5.1 会把元素重新
    #     拼接成一行并自行加引号，含空格/反斜杠的路径容易被改写
    # 因此这里手工构造 argv 字符串：只有真正需要引号的参数才加，
    # 反斜杠路径保持原样（Windows 命令行解析里 \ 不是转义符）。
    function Format-Arg {
        param([string]$Value)
        if ($Value -match '[\s"]') {
            # 含空格 → 加双引号；内部双引号转义为 \"。
            # 反斜杠在 Windows 命令行解析里不是转义符，不要动。
            return '"' + ($Value -replace '"', '\"') + '"'
        }
        return $Value
    }

    $argList = @(
        'mount'
        "${RemoteName}:${RemotePath}"
        $DriveLetter
        '--config'
        $ConfPath
        '--volname'
        $VolName
        # ★ 不用 --network-mode（2026-11-10 实测修正）
        #   带上它时 WinFsp 把卷伪装成网络驱动器（DriveType=4，
        #   net use 显示 \\server\<型号>）。WNetGetConnection 能查到，
        #   但资源管理器右键「断开连接」实际调用的
        #   WNetCancelConnection2 返回 2250 ERROR_NOT_CONNECTED ——
        #   WinFsp.Np 不实现 NPCancelConnection，点了毫无反应。
        #   改为固定盘后，右键菜单里不会再出现那个无效的「断开连接」，
        #   由 install_shell_menu.ps1 注册的自定义菜单项负责断开。
        '--no-modtime'
        '--links'
        # ★ --network-mode 不能去掉（2026-11-10 对照实测）
        #   固定盘形态下 WinFsp 会拒绝删除刚写入的文件（立刻删、等 6s
        #   再删都 ACCESS_DENIED）；网络盘形态写/读/删全部正常。
        #   --file-perms 0777 与 --vfs-cache-mode writes 会让连写都被拒，勿用。
        # 代价：资源管理器会显示 Windows 自带的「断开连接」，其底层
        #   WNetCancelConnection2 返回 2250（WinFsp.Np 不实现取消）。
        #   install_shell_menu.ps1 会覆盖该动词或另加可用菜单项。
        '--network-mode'
        '--vfs-cache-mode'
        'minimal'
        '--sftp-disable-concurrent-reads'
        '--buffer-size'
        '16M'
        '--log-file'
        $LogFile
        '--log-level'
        'INFO'
    )
    $argLine = ($argList | ForEach-Object { Format-Arg $_ }) -join ' '

    # 调试留痕：把真正下发的命令行写进日志，便于排错
    Write-Verbose "rclone launch: $argLine"
    try {
        Add-Content -LiteralPath (Join-Path $env:TEMP 'pm_launch_trace.txt') -Value $argLine -Encoding UTF8
    } catch { }

    # ---------------------------------------------------------------- 启动方式
    # 关键：rclone 进程必须脱离调用方的进程树。
    #
    # 用 WMI 的 Win32_Process.Create 创建：这样进程的父进程是系统服务
    # WmiPrvSE.exe，而不是当前 PowerShell。调用方（无论是我用工具跑的
    # 还是用户的启动器）退出后，rclone 不会被连带回收，盘符也就不会
    # 莫名其妙消失。Start-Process 做不到这点——它创建的进程仍是
    # 当前进程的后代，被上层沙箱/作业对象连带清理时一起死。
    $fullCmd = '"' + $RcloneExe + '" ' + $argLine

    # 逐级降级的启动参数。全部要求「无控制台窗口」：
    #   ① SW_HIDE + DETACHED_PROCESS —— 首选，rclone 彻底没有控制台，
    #      既不会在任务栏出现窗口，也不会因关掉任何终端被杀。
    #   ② 仅 SW_HIDE —— 个别 WMI 版本不接受 CreateFlags 时退回。
    #   ③ 无 startup 参数 —— 最后的兼容兜底（会产生可见控制台窗口，
    #      此时发出警告，因为用户关掉它就会掉线）。
    # 实测（2026-11-10）：① 与 ② 均为 ReturnValue=0 且 MainWindowHandle=0；
    #   CREATE_NO_WINDOW(0x08000000) 会返回 21，绝不能放进 CreateFlags。
    $startupVariants = @(
        @{ ShowWindow = [uint16]0; CreateFlags = [uint32]8 },   # ① DETACHED_PROCESS
        @{ ShowWindow = [uint16]0 }                              # ② SW_HIDE only
    )

    $launched = $false
    foreach ($props in $startupVariants) {
        try {
            $startup = New-CimInstance -ClassName Win32_ProcessStartup -ClientOnly `
                -Property $props -ErrorAction Stop
            $res = Invoke-CimMethod -ClassName Win32_Process -MethodName Create `
                -Arguments @{
                    CommandLine               = $fullCmd
                    ProcessStartupInformation = $startup
                } -ErrorAction Stop
            if ($res.ReturnValue -eq 0 -and $res.ProcessId -gt 0) {
                Write-Verbose "rclone launched hidden (pid $($res.ProcessId), props $($props.Keys -join ','))"
                $launched = $true
                break
            }
            Write-Verbose "WMI Create returned $($res.ReturnValue) with $($props.Keys -join ',')"
        } catch {
            Write-Verbose "WMI Create threw with $($props.Keys -join ','): $($_.Exception.Message)"
        }
    }

    if (-not $launched) {
        # 兼容兜底：不带 startup 参数（会弹控制台窗口，明确告知用户）
        try {
            $res = Invoke-CimMethod -ClassName Win32_Process -MethodName Create `
                -Arguments @{ CommandLine = $fullCmd } -ErrorAction Stop
            if ($res.ReturnValue -eq 0 -and $res.ProcessId -gt 0) {
                Write-Warn '此系统无法隐藏挂载进程窗口；请勿关闭 rclone 控制台窗口，否则盘符会掉线'
                $launched = $true
            }
        } catch { }
    }

    if (-not $launched) {
        # 最后退化路径：老系统上 WMI 可能被禁用。
        # 这里用 CreateNoWindow + WindowStyle Hidden 双保险，同样不产生可见窗口。
        Write-Verbose 'WMI Create unavailable, fallback to detached Start-Process'
        $launcher = Join-Path $env:TEMP ("pm_launch_{0}.ps1" -f [guid]::NewGuid().ToString('N').Substring(0, 8))
        $script = @"
Start-Process -FilePath '$RcloneExe' -ArgumentList '$argLine' -WindowStyle Hidden
"@
        [System.IO.File]::WriteAllText($launcher, $script, (New-Object System.Text.UTF8Encoding $true))
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe')
        $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$launcher`""
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $proc = [System.Diagnostics.Process]::Start($psi)
        [void]$proc.WaitForExit(20000)
        Start-Sleep -Milliseconds 300
        Remove-Item $launcher -Force -ErrorAction SilentlyContinue
    }

    # 返回实际运行 rclone 的进程（用于判断是否已退出）
    Start-Sleep -Milliseconds 800
    $running = Get-CimInstance Win32_Process -Filter "Name='rclone.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -like "*$RemoteName*" } |
        Select-Object -First 1
    if ($running) { return $running }
    return $null
}

function Test-DriveWritable {
    <#
      真实写一个文件并读回 —— 挂载成功的唯一可靠判据。

      ★ 2026-11-10 修正：删除探针文件**不能**作为判据。
        --vfs-cache-mode minimal 下刚写入的文件还在上传队列里，
        WinFsp 对它的 Delete 会返回 ACCESS_DENIED。旧实现把删除
        放在 try 内且异常即判失败，结果「盘符明明可写却被判挂载失败」，
        整批挂载被拖垮。现在删除只尽力而为，失败不影响结论。
        ★ 探针名必须每次随机：固定名会在 vfs cache 里累积同名对象，
          之后对该文件的写入被 WinFsp 拒绝，导致「盘正常却判挂载失败」。
    #>
    param([string]$DriveLetter)
    # 先列目录：能区分「卷正常」与「手机存储权限被拒」，且零副作用
    try { $null = [System.IO.Directory]::GetFileSystemEntries($DriveLetter + '\') }
    catch { return $false }

    # ★ 探针必须用**每次不同的随机名**（2026-11-10 血泪教训）：
    #   改成固定名 .phonemount_probe 后，--vfs-cache-mode minimal 里
    #   同名缓存对象会累积，后续对同名文件的写入被 WinFsp 直接拒绝，
    #   于是「盘其实好好的」却被判挂载失败，整批设备全挂不上。
    $file = $DriveLetter + '\_pm_probe_' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.txt'
    try {
        [System.IO.File]::WriteAllText($file, 'phone-mount-ok')
        $content = [System.IO.File]::ReadAllText($file)
        # 删除只尽力而为：刚写入的文件 WinFsp 常返回 ACCESS_DENIED，
        # 不能据此判挂载失败（见函数头注释）。
        try { [System.IO.File]::Delete($file) } catch { }
        if ($content -eq 'phone-mount-ok') { return $true }
        return $false
    } catch {
        return $false
    }
}

function Mount-Device {
    param($Phone, $Registry, $Paths, [string]$RcloneExe, [string]$ForceDrive)

    $existing = Get-DeviceEntry -Registry $Registry -Id $Phone.Id
    $drive = $ForceDrive
    if (-not $drive) { $drive = Allocate-Drive -Registry $Registry -DeviceId $Phone.Id }

    # ★ 幂等挂载（2026-11-10）：双击入口每次都会跑一遍全量扫描，
    #   旧实现无条件「先杀 rclone 再重挂」，用户正在用的盘会闪断 1-2 秒，
    #   而且手动断开的那台会被悄悄挂回来之外，其余盘也被无谓打断。
    #   现在：进程在 + 盘符真实可写 -> 保持不动，只补挂缺失的设备。
    #   -Force（强制重挂）或 -Drive（换盘符）时跳过此优化。
    # $Script:ForceRemount：本机 IP 变了（换网络），旧 SFTP 会话必然失效，
    # 此时不能再靠「进程在 + 可写」保持 —— 那个可写可能是 VFS 本地缓存。
    if (-not $Force -and -not $ForceDrive -and -not $Script:ForceRemount -and $existing -and $existing.drive) {
        $liveProc = Get-CimInstance Win32_Process -Filter "Name='rclone.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -match "ph_$([regex]::Escape($Phone.Id))" } |
            Select-Object -First 1
        if ($liveProc -and (Test-DriveWritable -DriveLetter $existing.drive)) {
            Write-Info "$($Phone.Model)  $($existing.drive)  已连接，保持现有挂载"
            return [pscustomobject]@{ Success = $true; Drive = $existing.drive; Device = $Phone.Id; Kept = $true }
        }
    }

    $volName = ($Phone.Model -replace '[^A-Za-z0-9 _-]', '').Trim()
    if (-not $volName) { $volName = 'PHONE' }
    # ★ 卷名必须全局唯一（2026-11-22）：两台 Podroid 机型同为
    #   "Podroid-Alpine3.24.2"，卷名撞车 -> WinFsp 报
    #   "Cannot create WinFsp-FUSE file system (Status=80070050)"，
    #   先挂的占住、后挂的失败。用设备 ID 尾 4 位做后缀区分，且总长 <=28。
    $volSuffix = ($Phone.Id -replace '[^A-Za-z0-9]', '').Substring([Math]::Max(0, $Phone.Id.Length - 4))
    if ($Phone.Id.Length -lt 4) { $volSuffix = $Phone.Id }
    if ($volName.Length + 1 + $volSuffix.Length -gt 28) {
        $volName = $volName.Substring(0, 28 - 1 - $volSuffix.Length)
    }
    $volName = $volName + '-' + $volSuffix

    # 清理同名旧挂载
    Stop-RcloneForDevice -Registry $Registry -DeviceId $Phone.Id -Silent

    # 端口与远端路径按设备类型取（Termux: 8022 + /storage/emulated/0；
    # Podroid: 9922 + /），不能写死。
    $port = $Phone.Port; if (-not $port) { $port = $Script:SshPort }
    $remotePath = $Phone.RemotePath; if (-not $remotePath) { $remotePath = $Script:RemotePath }

    # 写入登记表
    $entry = [pscustomobject]@{
        id          = $Phone.Id
        name        = $(if ($existing -and $existing.name) { $existing.name } else { $Phone.Model })
        model       = $Phone.Model
        user        = $Phone.User
        port        = $port
        host        = $Phone.Host
        hostkey     = $Phone.HostKeyMaterial
        fingerprint = $Phone.Fingerprint
        drive       = $drive
        kind        = $(if ($Phone.Kind) { $Phone.Kind } else { 'termux' })
        remotepath  = $remotePath
        firstSeen   = $(if ($existing -and $existing.firstSeen) { $existing.firstSeen } else { (Get-Date).ToString('s') })
        lastSeen    = (Get-Date).ToString('s')
    }
    $Registry.devices.PSObject.Properties | Where-Object { $_.Name -eq $Phone.Id } |
        ForEach-Object { $_.Value = $entry }
    if (-not ($Registry.devices.PSObject.Properties.Name -contains $Phone.Id)) {
        # devices 是 PSCustomObject，Add-Member 必须打在它身上，
        # 否则设备会挂到 $Registry 顶层（曾导致 rclone.conf 写空）。
        $Registry.devices | Add-Member -NotePropertyName $Phone.Id -NotePropertyValue $entry -Force
    }
    Save-Registry -Registry $Registry
    Write-RcloneConfig -Registry $Registry -Paths $Paths

    $remoteName = "ph_$($Phone.Id)"
    $logFile = Join-Path $Paths.LogDir ("rclone_$($Phone.Id).log")
    $proc = Start-RcloneMount -RcloneExe $RcloneExe -RemoteName $remoteName `
        -RemotePath $remotePath -DriveLetter $drive -VolName $volName `
        -ConfPath $Paths.Conf -LogFile $logFile

    # 等待挂载就绪。
    # 早期版本每次固定 sleep 2 秒才做第一次检查，即使挂载 300ms 就绪
    # 也要白等 1.7 秒。改成渐进等待：200ms 起，失败再逐级拉长，
    # 最长仍受总超时约束（与原 24×2s = 48s 等价）。
    $ok = $false
    $waitMs = 200
    # 上限从 48 次（~90 秒）收到 20 次（~17 秒）：一台手机坏了不能
    # 让双击入口卡住整批设备。权限/认证类错误不会自愈，提前判失败。
    for ($i = 0; $i -lt 20; $i++) {
        Start-Sleep -Milliseconds $waitMs
        if (Test-DriveWritable -DriveLetter $drive) { $ok = $true; break }
        if (-not $proc) { break }
        if ($waitMs -lt 1000) { $waitMs = [Math]::Min($waitMs * 2, 1000) }
        if ($i -ge 4 -and (Test-Path -LiteralPath $logFile)) {
            $tail = (Get-Content -LiteralPath $logFile -Tail 6 -ErrorAction SilentlyContinue) -join "`n"
            if ($tail -match 'permission denied|Authentication failed|connection refused|Failed to create file system') { break }
        }
    }

    if ($ok) {
        $pidText = $(if ($proc) { $proc.ProcessId } else { '-' })
        Write-Ok "$($Phone.Model)  ->  $drive   (PID $pidText)"
        return [pscustomobject]@{ Success = $true; Drive = $drive; Device = $Phone.Id }
    } else {
        Write-Err "$($Phone.Model) 挂载失败"
        $tailText = ''
        if (Test-Path -LiteralPath $logFile) {
            $tailText = (Get-Content -LiteralPath $logFile -Tail 6 -ErrorAction SilentlyContinue) -join "`n"
            if ($tailText) { Write-Info "日志尾部:"; Write-Host $tailText -ForegroundColor DarkGray }
        }
        # 把可操作的失败原因写进结果文件（静默入口没有窗口可看）
        $reason = '详情见 rclone 日志'
        if ($tailText -match 'permission denied') {
            $reason = '手机存储权限被拒（Termux 缺 sdcard_rw 组）：在手机上打开一次 Termux 并允许存储权限'
        } elseif ($tailText -match 'Authentication failed|Permission denied \(publickey') {
            $reason = 'SSH 公钥认证失败：需在手机端重跑 setup_phone.sh'
        } elseif ($tailText -match 'connection refused|no route to host|i/o timeout') {
            $reason = 'SSH 连接失败：确认手机 Wi-Fi 在线且 sshd 已启动'
        }
        # ★ 失败后必须收掉进程与盘符，不能留下「此电脑里看得到、点开却拒绝访问」的僵尸盘
        Stop-RcloneForDevice -Registry $Registry -DeviceId $Phone.Id -Silent
        return [pscustomobject]@{ Success = $false; Drive = $drive; Device = $Phone.Id; Reason = $reason }
    }
}

function Stop-RcloneForDevice {
    param($Registry, [string]$DeviceId, [switch]$Silent)
    $entry = Get-DeviceEntry -Registry $Registry -Id $DeviceId
    if (-not $entry -or -not $entry.drive) { return }

    $driveLetter = $entry.drive.TrimEnd(':')
    $procs = Get-CimInstance Win32_Process -Filter "Name='rclone.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -match "ph_$([regex]::Escape($DeviceId))" }

    foreach ($p in $procs) {
        try { Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop } catch { }
    }
    if ($procs) {
        if (-not $Silent) { Write-Info "已停止 $($entry.name) 的挂载进程" }
        # 等盘符真正从「此电脑」里消失再返回（WinFsp 卸载有几百毫秒延迟）。
        # 右键断开时用户立刻看结果，不能出现「命令跑完了盘还在」的错觉。
        for ($i = 0; $i -lt 20; $i++) {
            if (-not (Test-Path -LiteralPath ($entry.drive + '\'))) { break }
            Start-Sleep -Milliseconds 250
        }
    }
    # 仅清理可能的 net use 残留。固定盘挂载没有网络连接记录，
    # 这条命令会报 2250，属正常，必须彻底吞掉错误（ErrorActionPreference=Stop）。
    try { $null = & net.exe use "$($entry.drive)" /delete /y 2>$null } catch { }
}

# =====================================================================
#  子命令实现
# =====================================================================

function Invoke-Doctor {
    Write-Step '环境检查'
    $Paths = Initialize-Paths
    Write-Info "运行目录 : $($Paths.Dir)"

    $rc = Get-RclonePath
    if ($rc) { Write-Ok "rclone   : $rc" } else { Write-Err 'rclone 未安装 —— 运行 setup 安装' }

    if (Test-WinFsp) { Write-Ok 'WinFsp   : 已安装（挂载所需）' } else { Write-Err 'WinFsp 未安装 —— 运行 setup 安装' }

    $ssh = Get-SshPath
    if ($ssh) { Write-Ok "ssh      : $ssh" } else { Write-Err 'ssh 客户端缺失 —— 运行 setup 安装' }

    $pub = Get-PublicKey
    if ($pub) { Write-Ok "公钥     : $($pub.Substring(0, [Math]::Min(46, $pub.Length)))..." }
    else { Write-Warn '未找到公钥 —— 运行 setup 生成密钥' }

    if (Test-Path $Paths.KeyFile) { Write-Ok "rclone 私钥: $($Paths.KeyFile)" }
    else { Write-Warn 'rclone 私钥未准备 —— 运行 setup' }
}

function Invoke-Setup {
    Write-Step '准备运行环境'

    if (-not (Get-RclonePath)) {
        Write-Info '安装 rclone ...'
        try {
            & winget install --id Rclone.Rclone --accept-source-agreements --accept-package-agreements --silent 2>&1 | Out-Null
        } catch { }
        $rc = Get-RclonePath
        if ($rc) { Write-Ok 'rclone 安装完成' } else { Write-Warn 'rclone 自动安装失败，请手动下载 https://rclone.org/downloads/' }
    } else {
        Write-Ok 'rclone 已就绪'
    }

    if (-not (Test-WinFsp)) {
        Write-Info '安装 WinFsp（挂载驱动，需管理员）...'
        try {
            & winget install --id WinFsp.WinFsp --accept-source-agreements --accept-package-agreements --silent 2>&1 | Out-Null
        } catch { }
        if (Test-WinFsp) { Write-Ok 'WinFsp 安装完成' }
        else { Write-Warn 'WinFsp 安装失败，请手动下载 https://winfsp.dev/rel/ （需管理员）' }
    } else {
        Write-Ok 'WinFsp 已就绪'
    }

    Initialize-Keys | Out-Null
    Write-Ok '密钥准备完成'

    $pub = Get-PublicKey
    Write-Host
    Write-Host '  手机端首次设置（只需做一次）' -ForegroundColor Yellow
    Write-Host '  --------------------------------------------------'
    Write-Host '  1) 手机安装 Termux，打开后运行：'
    Write-Host '       pkg install openssh termux-api'
    Write-Host '  2) 把本文件夹里的 setup_phone.sh 传到手机 Termux，'
    Write-Host '     或直接在 Termux 里新建文件粘贴其内容。'
    Write-Host '  3) 执行时带上下面这行公钥：'
    Write-Host
    Write-Host "       bash setup_phone.sh --pubkey `"$pub`"" -ForegroundColor White
    Write-Host
    Write-Host '  完成后回到电脑运行：  PhoneMount.ps1 scan' -ForegroundColor Cyan
    Write-Host
}

function Invoke-Scan {
    $registry = Get-Registry
    # 远程模式下 scan 也要扫「家里网段」，不能扫酒店网段
    $phones = Find-Phones -ExplicitHost $HostIP -HomeSubnet:$RemoteMode -Registry $registry

    Write-Host
    if ($phones.Count -eq 0) {
        Write-Warn '未发现可用手机。请确认：'
        Write-Info '  · 手机与电脑在同一 Wi-Fi'
        Write-Info '  · 手机 Termux 里已启动 sshd（sh ~/.termux/boot/start-sshd）'
        Write-Info '  · 已执行 setup_phone.sh 写入公钥'
        if ($script:PendingDevices -and $script:PendingDevices.Count -gt 0) {
            Write-Host
            $needAuth = @($script:PendingDevices | Where-Object { $_.Status -eq 'denied' })
            if ($needAuth.Count -gt 0) {
                Write-Warn "检测到 $($needAuth.Count) 台运行着 Termux SSH 但未授权本机的设备："
                foreach ($d in $needAuth) { Write-Info "  · $($d.Host)" }
                Write-Info '  在这些设备上执行 setup_phone.sh 写入公钥后即可挂载。'
            }
            $other = @($script:PendingDevices | Where-Object { $_.Status -ne 'denied' })
            if ($other.Count -gt 0) {
                Write-Warn "另有 $($other.Count) 个地址开着 SSH 端口但连接失败："
                foreach ($d in $other) { Write-Info "  · $($d.Host)" }
                Write-Info '  可能是 sshd 未启动，或已重启导致密钥变化 —— 可在该设备上重新执行 setup_phone.sh。'
            }
        }
        return
    }

    $table = @()
    foreach ($p in $phones) {
        $entry = Get-DeviceEntry -Registry $registry -Id $p.Id
        $table += [pscustomobject]@{
            ID    = $p.Id
            IP    = $p.Host
            类型  = $(if ($p.Kind -eq 'podroid') { 'Podroid' } else { 'Termux' })
            型号  = $p.Model
            盘符  = $(if ($entry -and $entry.drive) { $entry.drive } else { '-' })
            来源  = $p.Source
        }
    }
    $table | Format-Table -AutoSize | Out-String | Write-Host
    Write-Info "共发现 $($table.Count) 台设备"
    if ($script:PendingDevices -and $script:PendingDevices.Count -gt 0) {
        Write-Host
        $needAuth = @($script:PendingDevices | Where-Object { $_.Status -eq 'denied' })
        if ($needAuth.Count -gt 0) {
            Write-Warn "另有 $($needAuth.Count) 台设备运行着 Termux SSH 但未授权本机："
            foreach ($d in $needAuth) { Write-Info "  · $($d.Host)" }
            Write-Info '  在这些设备上执行 setup_phone.sh 写入公钥后即可挂载。'
        }
        $other = @($script:PendingDevices | Where-Object { $_.Status -ne 'denied' })
        if ($other.Count -gt 0) {
            Write-Warn "另有 $($other.Count) 个地址开着 SSH 端口但连接失败："
            foreach ($d in $other) { Write-Info "  · $($d.Host)" }
            Write-Info '  可能是 sshd 未启动，或已重启导致密钥变化 —— 可在该设备上重新执行 setup_phone.sh。'
        }
    }
}

# =====================================================================
#  自动网络判定（-AutoMode，2026-11-12）
#
#  目标：用户只双击一次，脚本自己判断「在家 / 外地」。
#    在家 -> 关掉 Tailscale 子网路由，走本地直连（不依赖NAS容器）；
#    外地 -> 自动确保 Tailscale 服务/登录/连接，再打开子网路由。
#
#  判据不靠 SSID 白名单（换路由器 / 多 AP 就失效），而是：
#    「先撤销隧道，再从纯本地链路能否连上已登记手机的 SSH 端口」。
#  这就是「检测到局域网」的硬判据；本机 IP+网关是否在家网段只作弱辅助，
#  因为外地热点也常复用 192.168.1.0/24，不能单独当主判据。
# =====================================================================

$Script:TsExe = 'C:\Program Files\Tailscale\tailscale.exe'

function Get-HomeSubnetPrefixes {
    param($Registry)
    $prefixes = @()
    if ($Registry -and $Registry.devices) {
        foreach ($prop in $Registry.devices.PSObject.Properties) {
            $h = $prop.Value.host
            if ($h -match '^(\d{1,3}\.\d{1,3}\.\d{1,3})\.\d{1,3}$') { $prefixes += $Matches[1] }
        }
    }
    return @($prefixes | Select-Object -Unique)
}

function Get-RegisteredEndpoints {
    param($Registry)
    $eps = @()
    if ($Registry -and $Registry.devices) {
        foreach ($prop in $Registry.devices.PSObject.Properties) {
            $d = $prop.Value
            if (-not $d.host) { continue }
            $port = $d.port; if (-not $port) { $port = $Script:SshPort }
            $eps += [pscustomobject]@{ Host = $d.host; Port = [int]$port }
        }
    }
    return @($eps)
}

function Get-TailscalePrefs {
    <#
      debug prefs 的 JSON 里可能含非 UTF-8 字符（中文显示名等），
      ConvertFrom-Json 会直接抛错；只取三个布尔字段，用正则读最稳。
    #>
    param([string]$TsExe = $Script:TsExe)
    $p = [pscustomobject]@{
        Installed   = (Test-Path -LiteralPath $TsExe)
        Readable    = $false
        RouteAll    = $false
        WantRunning = $false
        LoggedOut   = $false
    }
    if (-not $p.Installed) { return $p }
    try {
        $raw = (& $TsExe debug prefs 2>$null) -join "`n"
        if ($raw) {
            $p.Readable = $true
            if ($raw -match '"RouteAll"\s*:\s*(true|false)')    { $p.RouteAll    = ($Matches[1] -eq 'true') }
            if ($raw -match '"WantRunning"\s*:\s*(true|false)') { $p.WantRunning = ($Matches[1] -eq 'true') }
            if ($raw -match '"LoggedOut"\s*:\s*(true|false)')   { $p.LoggedOut   = ($Matches[1] -eq 'true') }
        }
    } catch { }
    return $p
}

function Test-TailscaleSubnetRoute {
    <# 只看指向 Tailscale 接口 / 100.100.100.100 的家里网段路由；
       本地 on-link 那条（NextHop 0.0.0.0）不算。
       同时兼容 /24 宣告和三条 /32 宣告（酒店网段撞 192.168.1.0/24 时用）。 #>
    param([string]$HomePrefix)
    if (-not $HomePrefix) { return $false }
    $tsIf = @(Get-NetAdapter -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match 'Tailscale' -or $_.InterfaceDescription -match 'Tailscale' } |
        ForEach-Object { $_.ifIndex })
    $routes = @(Get-NetRoute -ErrorAction SilentlyContinue |
        Where-Object {
            ($_.DestinationPrefix -like "$HomePrefix.*") -and
            ($_.NextHop -eq '100.100.100.100' -or ($tsIf -contains $_.ifIndex))
        })
    return ($routes.Count -gt 0)
}

function Wait-TailscaleSubnetRoute {
    param([string]$HomePrefix, [bool]$Want, [int]$TimeoutMs = 6000)
    if (-not $HomePrefix) { return $true }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    do {
        if ((Test-TailscaleSubnetRoute -HomePrefix $HomePrefix) -eq $Want) { return $true }
        Start-Sleep -Milliseconds 250
    } while ($sw.ElapsedMilliseconds -lt $TimeoutMs)
    return $false
}

function Set-TailscaleAcceptRoutes {
    param([bool]$Enable, [string]$HomePrefix, [string]$TsExe = $Script:TsExe)
    $flag = if ($Enable) { '--accept-routes=true' } else { '--accept-routes=false' }
    $out = ''
    $ok = $false
    try {
        $out = (& $TsExe set $flag 2>&1 | Out-String).Trim()
        $ok = ($LASTEXITCODE -eq 0)
    } catch { $out = $_.Exception.Message; $ok = $false }
    $routeOk = $false
    if ($ok) { $routeOk = Wait-TailscaleSubnetRoute -HomePrefix $HomePrefix -Want $Enable -TimeoutMs 6000 }
    return [pscustomobject]@{ Ok = $ok; RouteOk = $routeOk; Output = $out }
}

function Invoke-TailscaleUp {
    <#
      tailscale up 不带任何参数 = 把 WantRunning 置回 true，不改其它设置
      （官方 help：「opposite of tailscale down」）。已登出时可能触发交互式
      认证，不能无限等，故用进程 + 超时包一层。
    #>
    param([string]$TsExe = $Script:TsExe, [int]$TimeoutMs = 12000)
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $TsExe
        $psi.Arguments = 'up'
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true
        $proc = [System.Diagnostics.Process]::Start($psi)
        if (-not $proc.WaitForExit($TimeoutMs)) {
            try { $proc.Kill() } catch { }
            return 'tailscale up 超时（可能需要交互式登录）'
        }
        return ($proc.StandardOutput.ReadToEnd() + "`n" + $proc.StandardError.ReadToEnd()).Trim()
    } catch { return $_.Exception.Message }
}

function Get-LocalProbeResult {
    <#
      对登记的 (IP, 端口) 做可靠 TCP 探活，返回能连上的 IP。
      Test-TcpPort 用 ConnectAsync + IsCompleted && Connected，
      不是会假阳性的 BeginConnect/WaitOne（见 9.6）。
    #>
    param($Endpoints, [int]$TimeoutMs = 1200)
    $open = @()
    foreach ($port in @($Endpoints | ForEach-Object { $_.Port } | Select-Object -Unique)) {
        $ips = @($Endpoints | Where-Object { $_.Port -eq $port } | ForEach-Object { $_.Host } | Select-Object -Unique)
        if ($ips.Count -eq 0) { continue }
        $open += @(Test-TcpPort -Targets $ips -Port ([int]$port) -TimeoutMs $TimeoutMs)
    }
    return @($open | Select-Object -Unique)
}

function Get-AutoModeDecision {
    <#
      纯判定函数，便于回归测试：
        >=2 台本地可达            -> 在家（两台 SSH 端口同时被无关设备占用概率极低）
        1 台 + 本机在家网段        -> 在家
        1 台 + 本机不在家网段      -> 外地（保守，宁可开隧道）
        0 台                      -> 外地
      「本机在家网段」只作弱辅助：外地热点也常复用 192.168.1.0/24。
    #>
    param([int]$LocalReachable, [bool]$LocalInHomeSubnet)
    if ($LocalReachable -ge 2) { return 'Home' }
    if ($LocalReachable -eq 1) { if ($LocalInHomeSubnet) { return 'Home' } else { return 'Remote' } }
    return 'Remote'
}

function Ensure-TailscaleReady {
    <# 外地分支：服务 -> 登录状态 -> 连接 -> 子网路由 -> 手机可达，逐级确认。 #>
    param([string]$HomePrefix, $Registry, [string]$TsExe = $Script:TsExe)
    $notes = New-Object System.Collections.Generic.List[string]
    if (-not (Test-Path -LiteralPath $TsExe)) {
        $notes.Add('未安装 Tailscale 客户端')
        return [pscustomobject]@{ Ok = $false; Recovered = $false; Notes = $notes.ToArray() }
    }

    $recovered = $false
    $svc = Get-Service -Name 'Tailscale' -ErrorAction SilentlyContinue
    if (-not $svc) {
        $notes.Add('未找到 Tailscale 服务')
    } elseif ($svc.Status -ne 'Running') {
        $notes.Add('Tailscale 服务未运行，尝试启动')
        try { Start-Service -Name 'Tailscale' -ErrorAction Stop; $recovered = $true }
        catch { $notes.Add('启动失败（可能需要管理员权限）：' + $_.Exception.Message) }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        while ($sw.ElapsedMilliseconds -lt 8000) {
            $svc = Get-Service -Name 'Tailscale' -ErrorAction SilentlyContinue
            if ($svc -and $svc.Status -eq 'Running') { break }
            Start-Sleep -Milliseconds 300
        }
    }

    $prefs = Get-TailscalePrefs -TsExe $TsExe
    if (-not $prefs.Readable) {
        $notes.Add('无法读取 Tailscale 状态（服务可能未就绪）')
    } elseif ($prefs.LoggedOut) {
        # 认证这一步脚本无法代替：必须用户在浏览器/托盘完成一次登录。
        $notes.Add('Tailscale 已登出：需你在托盘点 Log in 完成一次认证（脚本无法代替登录）')
        $gui = Join-Path $env:ProgramFiles 'Tailscale\tailscale-ipn.exe'
        if (Test-Path -LiteralPath $gui) {
            try { Start-Process -FilePath $gui | Out-Null; $notes.Add('已为你打开 Tailscale 界面') } catch { }
        }
        return [pscustomobject]@{ Ok = $false; Recovered = $recovered; Notes = $notes.ToArray() }
    }

    if ($prefs.Readable -and -not $prefs.WantRunning) {
        $notes.Add('Tailscale 处于断开状态，自动执行 tailscale up')
        $up = Invoke-TailscaleUp -TsExe $TsExe
        if ($up) { $notes.Add('  ' + $up) }
        $recovered = $true
    }

    $set = Set-TailscaleAcceptRoutes -Enable $true -HomePrefix $HomePrefix -TsExe $TsExe
    if (-not $set.Ok) {
        $notes.Add('开启子网路由失败：' + $set.Output)
        return [pscustomobject]@{ Ok = $false; Recovered = $recovered; Notes = $notes.ToArray() }
    }
    if (-not $set.RouteOk) {
        $notes.Add('已开 --accept-routes，但 /24 路由未指向 Tailscale（NAS subnet router 可能不在线）')
        return [pscustomobject]@{ Ok = $false; Recovered = $recovered; Notes = $notes.ToArray() }
    }
    $notes.Add('子网路由已指向 Tailscale')

    # 真判据：开了路由之后，手机 SSH 端口要真的能连上（不看托盘、不看 ping）
    $eps = @(Get-RegisteredEndpoints -Registry $Registry)
    $reach = @(Get-LocalProbeResult -Endpoints $eps -TimeoutMs 1500)
    $notes.Add("经隧道探到 $($reach.Count)/$($eps.Count) 台手机 SSH 端口")
    if ($reach.Count -eq 0) {
        $notes.Add('隧道已开但手机不可达：检查NAS、subnet router 容器与三台手机是否在线')
    }
    return [pscustomobject]@{ Ok = ($reach.Count -gt 0); Recovered = $recovered; Notes = $notes.ToArray() }
}

function Resolve-AutoNetworkMode {
    param($Registry, $Paths)
    $prefixes = @(Get-HomeSubnetPrefixes -Registry $Registry)
    $homePrefix = if ($prefixes.Count -gt 0) { $prefixes[0] } else { '' }
    $eps = @(Get-RegisteredEndpoints -Registry $Registry)
    $notes = New-Object System.Collections.Generic.List[string]

    if ($eps.Count -eq 0) {
        $notes.Add('登记表为空，按在家模式本地扫描处理')
        $Script:RouteNote = '在家模式（自动）：登记表为空，本地直连扫描'
        $Script:AutoNote = ($notes -join '；')
        return [pscustomobject]@{ Mode = 'Home'; ForceRemount = $false; TailscaleOk = $false; Notes = $notes.ToArray() }
    }

    # 1) 先撤销子网路由，保证下面的探活是「纯本地链路」而不是隧道回环。
    #    不做这步的话，人在外地且路由残留时会被误判成在家。
    $prefs0 = Get-TailscalePrefs
    if ($prefs0.Installed -and $prefs0.RouteAll) {
        $off = Set-TailscaleAcceptRoutes -Enable $false -HomePrefix $homePrefix
        if ($off.Ok -and $off.RouteOk) { $notes.Add('已先关闭子网路由，做纯本地探活') }
        else { $notes.Add('关闭子网路由未完全生效，本地探活结果可能偏乐观') }
    }

    # 2) 本地链路探活
    $reach = @(Get-LocalProbeResult -Endpoints $eps -TimeoutMs 1200)
    $notes.Add("本地直连探到 $($reach.Count)/$($eps.Count) 台手机 SSH 端口")

    # 3) 弱辅助：本机 IP 与默认网关是否都落在家里网段
    $localIPs = @(Get-LocalIPv4 | Where-Object { $_ -notlike '100.*' -and $_ -notlike '169.254.*' })
    $gw = @(Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
        Sort-Object RouteMetric | Select-Object -First 1 -ExpandProperty NextHop)
    $localInHome = $false
    if ($homePrefix) {
        $localInHome = ((@($localIPs | Where-Object { $_ -like "$homePrefix.*" }).Count -gt 0) -and
                        (@($gw | Where-Object { $_ -like "$homePrefix.*" }).Count -gt 0))
    }
    $notes.Add("本机在家网段=$localInHome（$($localIPs -join ',') / 网关 $($gw -join ',')）")

    $mode = Get-AutoModeDecision -LocalReachable $reach.Count -LocalInHomeSubnet $localInHome

    # 4) 按模式收尾
    $tsOk = $false
    $recovered = $false
    if ($mode -eq 'Remote') {
        $ensure = Ensure-TailscaleReady -HomePrefix $homePrefix -Registry $Registry
        foreach ($n in $ensure.Notes) { $notes.Add($n) }
        $tsOk = $ensure.Ok
        $recovered = $ensure.Recovered
        if ($tsOk) { $Script:RouteNote = '外地模式（自动）：已自动连上 Tailscale 并开启子网路由' }
        else       { $Script:RouteNote = '外地模式（自动）：Tailscale 未就绪（详见自动判定）' }
    } else {
        $prefs1 = Get-TailscalePrefs
        if ($prefs1.Installed -and $prefs1.RouteAll) {
            $off2 = Set-TailscaleAcceptRoutes -Enable $false -HomePrefix $homePrefix
            if (-not $off2.Ok) { $notes.Add('关闭子网路由失败，本地直连仍可能绕道隧道') }
        }
        $Script:RouteNote = '在家模式（自动）：已关闭 Tailscale 子网路由，本地直连'
    }

    # 5) 模式变化 / Tailscale 被重新拉起 -> 旧 SFTP 会话可能已死，强制重挂
    $modeFile = Join-Path $Paths.Dir 'last_network_mode.txt'
    $prev = ''
    if (Test-Path -LiteralPath $modeFile) {
        $prev = (Get-Content -LiteralPath $modeFile -Raw -ErrorAction SilentlyContinue).Trim()
    }
    try {
        [System.IO.File]::WriteAllText($modeFile, $mode, (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
    $force = (($prev -ne '') -and ($prev -ne $mode)) -or $recovered
    if ($force) { $notes.Add('网络模式变化 / Tailscale 被重新拉起，本次强制重挂') }

    $Script:AutoNote = ($notes -join '；')
    return [pscustomobject]@{ Mode = $mode; ForceRemount = $force; TailscaleOk = $tsOk; Notes = $notes.ToArray() }
}

function Set-TailscaleRoutes {
    <#
      Tailscale subnet router 只有在 Windows 客户端「接受子网路由」开启时，
      才会把 192.168.1.x 塞进 WireGuard 隧道。该开关是持久化的，两个场景
      要求相反：
        · 在家开着 -> 本地 192.168.1.0/24 也绕道NAS容器（路由 metric 5
          压过本地 286），容器一挂，家里连 NAS 和手机都会全断
          （2026-11-12 内核 TUN 模式实测发生过一次）。
        · 外地没开 -> 流量走酒店本地 Wi-Fi，永远到不了家里的手机。
      所以按入口自动切换：默认（在家）关闭，-RemoteMode（外地直连）开启。
      未安装 Tailscale、服务未运行或命令失败一律静默跳过，绝不影响挂载。
    #>
    $Script:RouteNote = ''
    $ts = 'C:\Program Files\Tailscale\tailscale.exe'
    if (-not (Test-Path -LiteralPath $ts)) { return }

    $want = 'false'
    if ($RemoteMode) {
        $want = 'true'
        # 手工强制外地时同样把服务/登录/连接拉起来（与 -AutoMode 共用一套逻辑），
        # 不再出现「服务被关掉但脚本静默跳过、盘变成僵尸」的情况。
        $reg = Get-Registry
        $pre = @(Get-HomeSubnetPrefixes -Registry $reg)
        $hp = if ($pre.Count -gt 0) { $pre[0] } else { '' }
        $ensure = Ensure-TailscaleReady -HomePrefix $hp -Registry $reg -TsExe $ts
        if (-not $ensure.Ok) { Write-Warn ($ensure.Notes -join '；') }
    }
    try {
        $out = & $ts set "--accept-routes=$want" 2>&1 | Out-String
        $ok = ($LASTEXITCODE -eq 0)
    } catch {
        $out = $_.Exception.Message
        $ok = $false
    }

    if ($ok) {
        if ($RemoteMode) {
            $Script:RouteNote = '外地模式：已开启 Tailscale 子网路由（经NAS隧道访问家中手机）'
        } else {
            $Script:RouteNote = '在家模式：已关闭 Tailscale 子网路由（本地直连，不依赖NAS容器）'
        }
        Write-Ok $Script:RouteNote
    } else {
        $Script:RouteNote = "Tailscale 路由切换失败（目标 $want），本次沿用原设置"
        Write-Warn ($Script:RouteNote + ' ' + $out.Trim())
    }
}

function Write-MountResult {
    <#
      静默双击入口没有任何窗口，用户无法知道「到底扫到几台、挂上几台」。
      每次挂载结束写一份可核查的结果文本：数据目录一份，桌面挂载文件夹
      一份（若存在）。用 UTF-8 BOM，记事本打开不乱码。
    #>
    param($Paths, $Phones, $Results, [int]$FoundCount, $Registry)

    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('PhoneMount  最近一次挂载结果')
    $lines.Add('时间    : ' + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))
    $okN = @($Results | Where-Object { $_.Success }).Count
    $lines.Add("扫描到在线设备 $FoundCount 台，成功 $okN 台")
    $lines.Add('')
    foreach ($r in $Results) {
        $p = $Phones | Where-Object { $_.Id -eq $r.Device } | Select-Object -First 1
        $label = $(if ($p) { $p.Model } else { $r.Device })
        $state = $(if (-not $r.Success) { '挂载失败' } elseif ($r.Kept) { '已连接（本次保持）' } else { '已挂载' })
        $lines.Add(('  {0,-4} {1,-30} {2}' -f $r.Drive, $label, $state))
        if (-not $r.Success -and $r.Reason) { $lines.Add('       原因: ' + $r.Reason) }
    }
    if ($Results.Count -eq 0) { $lines.Add('  （本次没有可挂载的设备）') }

    # 已登记但本次完全没扫到的设备要单独列出，否则用户不知道少挂了哪台
    if ($Registry) {
        $handled = @($Results | ForEach-Object { $_.Device })
        $missing = @($Registry.devices.PSObject.Properties | Where-Object { $handled -notcontains $_.Name })
        if ($missing.Count -gt 0) {
            $lines.Add('')
            $lines.Add('本次未上线的已登记设备：')
            foreach ($m in $missing) {
                $d = $m.Value
                $hint = $(if ($d.kind -eq 'podroid') {
                    '需在手机上打开 Podroid 并启动虚拟机（9922 未监听）'
                } else {
                    '确认手机已开机解锁、连同一 Wi-Fi，且 Termux sshd 已启动'
                })
                $lines.Add(('  {0,-4} {1,-28} {2}' -f $d.drive, $d.name, $hint))
            }
        }
    }

    $lines.Add('')
    if ($Script:RouteNote) { $lines.Add('网络模式: ' + $Script:RouteNote) }
    if ($Script:AutoNote) { $lines.Add('自动判定: ' + $Script:AutoNote) }
    $lines.Add('断开：盘符右键 -> 「断开手机挂载」（系统自带的「断开连接」无效，勿点）。')
    # ★ 2026-11-12 起两个入口都走 -AutoMode，双击任意一个都会自动判断在家/外地，
    #   不再需要用户自己挑入口，也不再有「外地误点后台挂载必掉盘」的坑。
    $lines.Add('挂回：双击「后台挂载_无窗口.vbs」或「远程直连_无窗口.vbs」，脚本自动判断在家/外地。')
    $text = ($lines -join "`r`n") + "`r`n"

    $targets = @(Join-Path $Paths.Dir 'last_mount_result.txt')
    $desk = Join-Path ([Environment]::GetFolderPath('Desktop')) '手机挂载'
    if (Test-Path -LiteralPath $desk) { $targets += (Join-Path $desk '挂载结果.txt') }
    foreach ($t in $targets) {
        try {
            [System.IO.File]::WriteAllText($t, $text, (New-Object System.Text.UTF8Encoding $true))
        } catch { }
    }
}

function Invoke-Mount {
    $Paths = Initialize-Paths

    # ★ 自动网络判定（-AutoMode，2026-11-12）：必须早于路由切换和扫描。
    #   结果覆写脚本作用域的 $RemoteMode，后面的 Find-Phones / 开机补偿 /
    #   Write-MountResult 全部按实测模式走。两个桌面 VBS 都只传这一个开关。
    $Script:AutoHandled = $false
    $Script:AutoForceRemount = $false
    if ($AutoMode) {
        $auto = Resolve-AutoNetworkMode -Registry (Get-Registry) -Paths $Paths
        $script:RemoteMode = [System.Management.Automation.SwitchParameter]($auto.Mode -eq 'Remote')
        $Script:AutoForceRemount = $auto.ForceRemount
        $Script:AutoHandled = $true
        Write-Info ('自动判定：' + $auto.Mode + ' —— ' + $Script:AutoNote)
    }

    # ★ 换网络后旧 rclone 会话必死（2026-11-12 移动 WiFi 实测）：
    #   本机 IP 一变，原有 SFTP 长连接的源地址就失效；但
    #   --vfs-cache-mode minimal 的本地缓存仍能让「写 / 读 / 列目录」看起来成功，
    #   幂等分支会把僵尸盘判成「已连接，保持」，用户以为能用、实际上传全卡住。
    #   所以记录上次挂载时的本机 IPv4，变化即强制重挂（跳过幂等保持）。
    #   排除 Tailscale 的 100.x 与链路本地 169.254.x，只看物理网卡地址。
    $Script:ForceRemount = $false
    $ipFile = Join-Path $Paths.Dir 'last_local_ip.txt'
    $curIPs = @(Get-LocalIPv4 | Where-Object { $_ -notlike '100.*' -and $_ -notlike '169.254.*' } | Select-Object -Unique)
    $curIP = if ($curIPs.Count -gt 0) { ($curIPs -join ',') } else { '' }
    if ($curIP -and (Test-Path -LiteralPath $ipFile)) {
        $oldIP = (Get-Content -LiteralPath $ipFile -Raw -ErrorAction SilentlyContinue).Trim()
        if ($oldIP -and $oldIP -ne $curIP) {
            $Script:ForceRemount = $true
            Write-Warn "检测到本机网络变化（$oldIP -> $curIP），旧挂载会话可能已失效，本次强制重挂"
        }
    }
    $Script:LastLocalIP = $curIP
    $Script:LocalIPFile = $ipFile

    # 自动分支若发现模式变化 / 重新拉起过 Tailscale，旧 SFTP 会话可能已死，
    # 即使本机 IP 没变也要跳过幂等「保持」分支。
    if ($Script:AutoForceRemount) {
        $Script:ForceRemount = $true
        Write-Info '自动模式要求强制重挂（网络模式变化或 Tailscale 被重新拉起）'
    }

    # 必须先切路由再扫描：否则在家开着子网路由时，扫描结果本身就来自隧道，
    # 容器一出问题连"有几台在线"都会误判。切换失败不影响后续挂载。
    # -AutoMode 已在 Resolve-AutoNetworkMode 里走完「探活 -> 拉起 -> 最终路由」，
    # 跳过这里避免把刚开好的子网路由又切一次。
    if (-not $Script:AutoHandled) { Set-TailscaleRoutes }

    $rclone = Get-RclonePath
    if (-not $rclone) { throw 'rclone 未安装，请先运行 setup' }
    if (-not (Test-WinFsp)) { throw 'WinFsp 未安装，请先运行 setup（挂载驱动）' }

    Initialize-Keys | Out-Null
    $registry = Get-Registry

    Write-Step '查找手机'

    # ★ 远程模式 IP 自愈（2026-11-12）：光猫没有静态 DHCP 绑定也能用。
    #   1) 快速路径：按 devices.json 登记的 IP 直连（秒级）
    #   2) 设备没找齐 = IP 漂移/路由器重启 -> 自动扫「家里网段」。
    #      ★ 必须用 -HomeSubnet：Get-LocalIPv4 在外地返回酒店网段，
    #        扫本机 /24 会扫错地方。实测走隧道扫家庭 /24 仅 11.7 s。
    #   3) 扫到的新 IP 写回 devices.json / rclone.conf，下次回到秒级。
    #   这样光猫侧不需要任何「静态 DHCP / 地址保留」功能。
    if ($RemoteMode) {
        # ★ 手工 -RemoteMode 也要写模式文件（2026-11-22 隧道验证踩坑）：
        #   模式文件此前只有 -AutoMode 写。若用户/诊断手工切到 Remote 后
        #   再点自动入口，Resolve-AutoNetworkMode 读到的 prev 仍是 Home，
        #   会判「模式没变」而保留隧道会话（盘还挂在 100.x 上、绕道NAS）。
        #   这里补写 Remote，确保下次自动判定 Home 时识别变化并强制重挂。
        if (-not $Script:AutoHandled) {
            $mf = Join-Path $Paths.Dir 'last_network_mode.txt'
            try { [System.IO.File]::WriteAllText($mf, 'Remote', (New-Object System.Text.UTF8Encoding($false))) } catch { }
        }
        if (-not $HostIP) {
            $knownHosts = @($registry.devices.PSObject.Properties |
                ForEach-Object { $_.Value.host } | Where-Object { $_ } | Select-Object -Unique)
            if ($knownHosts.Count -gt 0) { $HostIP = $knownHosts -join ',' }
        }
        $knownCount = @($registry.devices.PSObject.Properties).Count

        if ($HostIP) {
            $phones = Find-Phones -ExplicitHost $HostIP
            if ($knownCount -gt $phones.Count) {
                Write-Info "按登记 IP 只找到 $($phones.Count)/$knownCount 台，自动扫描家里网段重新发现 ..."
                $again = Find-Phones -HomeSubnet -Registry $registry
                $seen = @{}
                # ★ 强制数组化：Find-Phones 只找到 1 台时返回标量 PSObject，
                #   直接 += 会报「PSObject 不包含 op_Addition」(2026-11-22 新机接入踩到)。
                $phones = @($phones)
                foreach ($p in $phones) { $seen[$p.Id] = $true }
                foreach ($p in $again) {
                    if (-not $seen.ContainsKey($p.Id)) { $phones += $p; $seen[$p.Id] = $true }
                }
            }
        } else {
            $phones = Find-Phones -HomeSubnet -Registry $registry
        }

        # 幂等挂载会「保持」已有盘而不重写注册表，所以即使三台都还挂着，
        # 也要把扫描到的新 IP 同步回去，否则下次快速直连仍按旧 IP 探。
        $ipChanged = $false
        foreach ($p in $phones) {
            $e = Get-DeviceEntry -Registry $registry -Id $p.Id
            if ($e -and $e.host -and $e.host -ne $p.Host) {
                Write-Info "IP 已变化：$($e.name)  $($e.host) -> $($p.Host)（更新登记表）"
                $e.host = $p.Host
                $e.lastSeen = (Get-Date).ToString('s')
                $ipChanged = $true
            }
        }
        if ($ipChanged) {
            Save-Registry -Registry $registry
            Write-RcloneConfig -Registry $registry -Paths $Paths
        }
    } else {
        $phones = Find-Phones -ExplicitHost $HostIP
    }

    # ★ 开机延迟补偿（2026-11-10 实测，仅在家）
    #   your-phone-model 开机后 8022 要等几十秒才由 Termux:Boot / runsv 拉起 sshd。
    #   刚开机立刻双击会漏挂一台。发现数少于已登记设备数时，
    #   等 10 秒再扫一轮并合并结果（后台静默，用户无感）。
    #   远程模式不能走这里：会扫到酒店网段，已由上面的 -HomeSubnet 覆盖。
    if (-not $RemoteMode -and -not $HostIP -and -not $Device) {
        $knownCount = @($registry.devices.PSObject.Properties).Count
        if ($knownCount -gt $phones.Count) {
            Write-Info "有 $($knownCount - $phones.Count) 台已登记设备尚未上线，等待 10 秒后重扫 ..."
            Start-Sleep -Seconds 10
            $again = Find-Phones -ExplicitHost $HostIP
            $seen = @{}
            # ★ 强制数组化：同上，单机在线时 Find-Phones 返回标量，+= 会崩。
            $phones = @($phones)
            foreach ($p in $phones) { $seen[$p.Id] = $true }
            foreach ($p in $again) {
                if (-not $seen.ContainsKey($p.Id)) { $phones += $p; $seen[$p.Id] = $true }
            }
        }
    }

    if ($phones.Count -eq 0) {
        Write-Warn '未发现手机'
        Write-MountResult -Paths $Paths -Phones @() -Results @() -FoundCount 0 -Registry $registry
        return
    }

    # 补齐 host key 材料（rclone host_keys 固定用）
    foreach ($p in $phones) {
        if (-not $p.HostKeyMaterial) {
            $port = $p.Port; if (-not $port) { $port = $Script:SshPort }
            if ($p.Kind -eq 'podroid') {
                # Podroid 的 host key 在 /etc/dropbear/，不在 Termux 路径下
                $hk = Invoke-Ssh -TargetHost $p.Host -Port $port -User $p.User `
                        -Command 'cat /etc/dropbear/dropbear_ed25519_host_key.pub 2>/dev/null | cut -d" " -f1,2'
                if ($hk -is [string] -and $hk.Trim()) {
                    $p | Add-Member -NotePropertyName HostKeyMaterial -NotePropertyValue $hk.Trim() -Force
                }
            } else {
                $p | Add-Member -NotePropertyName HostKeyMaterial `
                    -NotePropertyValue (Get-PhoneHostKey -TargetHost $p.Host -Port $port) -Force
            }
        }
    }

    $targets = $phones
    if ($Device) {
        $targets = $phones | Where-Object { $_.Id -eq $Device -or $_.Model -like "*$Device*" }
        if ($targets.Count -eq 0) { throw "未找到设备: $Device" }
    }
    if (-not $All -and -not $Device -and $phones.Count -gt 1) {
        Write-Info "发现 $($phones.Count) 台手机，挂载全部（可用 -Device 精确指定）"
    }

    Write-Step '挂载'
    $results = @()
    $okCount = 0
    foreach ($p in $targets) {
        # 单台设备异常不能中断整批：捕获后继续挂下一台
        try {
            $res = Mount-Device -Phone $p -Registry $registry -Paths $Paths -RcloneExe $rclone -ForceDrive $Drive
        } catch {
            Write-Err "$($p.Model) 挂载异常: $($_.Exception.Message)"
            $res = [pscustomobject]@{ Success = $false; Drive = '-'; Device = $p.Id }
        }
        $results += $res
        if ($res.Success) { $okCount++ }
    }

    # 只有本次确实挂上了设备才记录本机 IP，否则下次换网检测会失去基准。
    if ($okCount -gt 0 -and $Script:LastLocalIP -and $Script:LocalIPFile) {
        try {
            [System.IO.File]::WriteAllText($Script:LocalIPFile, $Script:LastLocalIP, (New-Object System.Text.UTF8Encoding($false)))
        } catch { }
    }

    Write-MountResult -Paths $Paths -Phones $targets -Results $results -FoundCount $phones.Count -Registry $registry

    Write-Host
    if ($okCount -gt 0) {
        Write-Host "  成功挂载 $okCount 台手机。" -ForegroundColor Green
        Write-Host '  在「此电脑」里可以看到对应盘符。' -ForegroundColor Gray
    } else {
        Write-Err '没有成功挂载任何设备'
    }
}

function Invoke-Unmount {
    $registry = Get-Registry
    Write-Step '卸载'

    # 资源管理器右键菜单传进来的是盘符（"Y:" 或 "Y:\"）。
    # -Drive 在 mount 动作里表示「指定挂载盘符」，在 unmount 动作里
    # 表示「按盘符反查设备并断开」—— 这是「我自己掌控断开」的入口。
    if ($Drive) {
        $want = (($Drive -replace '[\\:]', '')).ToUpper() + ':'
        $match = $null
        foreach ($prop in $registry.devices.PSObject.Properties) {
            $dv = $prop.Value.drive
            if (-not $dv) { continue }
            $norm = (($dv.ToString() -replace '[\\:]', '')).ToUpper() + ':'
            if ($norm -eq $want) { $match = $prop; break }
        }
        if (-not $match) {
            Write-Info "$want 不是手机挂载盘，忽略（非手机盘不受影响）"
            return
        }
        Stop-RcloneForDevice -Registry $registry -DeviceId $match.Name
        Write-Ok "$($match.Value.name)  $want  已断开"
        return
    }

    if ($Device) {
        $entry = Get-DeviceEntry -Registry $registry -Id $Device
        if (-not $entry) { throw "设备未登记: $Device" }
        Stop-RcloneForDevice -Registry $registry -DeviceId $Device
        Write-Ok "$($entry.name) 已卸载"
        return
    }

    $ids = @($registry.devices.PSObject.Properties.Name)
    if ($ids.Count -eq 0) { Write-Info '没有已登记的设备'; return }
    foreach ($id in $ids) {
        Stop-RcloneForDevice -Registry $registry -DeviceId $id
    }
    Write-Ok "已卸载 $($ids.Count) 台设备"
}

function Invoke-Status {
    $registry = Get-Registry
    Write-Step '当前挂载状态'

    $procs = Get-CimInstance Win32_Process -Filter "Name='rclone.exe'" -ErrorAction SilentlyContinue
    $live = @{}
    foreach ($p in $procs) {
        if ($p.CommandLine -match 'ph_([A-Za-z0-9_-]+)') { $live[$Matches[1]] = $p.ProcessId }
    }

    $rows = @()
    foreach ($prop in $registry.devices.PSObject.Properties) {
        $d = $prop.Value
        $hasProc = $live.ContainsKey($d.id)
        # 不能只看 rclone 进程：手机存储权限被拒时 WinFsp 卷照样建立、
        # Test-Path 也返回 true，但盘完全打不开。以真实写读为准。
        $driveOk = $false
        if ($d.drive) { $driveOk = Test-DriveWritable -DriveLetter $d.drive.ToString() }
        $state = $(if ($hasProc -and $driveOk) { '已挂载' } elseif ($hasProc) { '异常(盘符不可访问)' } else { '未挂载' })
        # 注意：PID 是 PowerShell 只读变量（当前进程 ID），不能用作属性名
        $procId = $(if ($hasProc) { $live[$d.id] } else { '-' })
        $rows += [pscustomobject]@{
            名称 = $d.name; 类型 = $(if ($d.kind -eq 'podroid') { 'Podroid' } else { 'Termux' });
            型号 = $d.model; IP = $d.host; 盘符 = $d.drive; 状态 = $state; 进程号 = $procId
        }
    }

    if ($rows.Count -eq 0) {
        Write-Info '还没有登记任何设备'
        return
    }
    $rows | Format-Table -AutoSize | Out-String | Write-Host
}

function Find-Python {
    <#
      找一个能 import paramiko 的 Python。
      优先用 PATH 上的，其次扫 WorkBuddy 的 venv（那里通常已装 paramiko）。
    #>
    $cands = @()
    foreach ($n in @('python', 'python3', 'py')) {
        $c = Get-Command $n -ErrorAction SilentlyContinue
        if ($c) { $cands += $c.Source }
    }
    # WorkBuddy 内置 venv
    $venv = Join-Path $env:USERPROFILE '.workbuddy\binaries\python\envs\default\Scripts\python.exe'
    if (Test-Path $venv) { $cands += $venv }

    foreach ($c in $cands) {
        try {
            $r = & $c -c "import paramiko" 2>&1
            if ($LASTEXITCODE -eq 0) { return $c }
        } catch { }
    }
    # 没有带 paramiko 的就退而求其次，返回第一个能跑的 Python
    if ($cands.Count -gt 0) { return $cands[0] }
    return $null
}

function Invoke-Ensure {
    <#
      确保手机侧 sshd 活着、且处于正确的 SELinux 上下文。

      为什么需要这一步：
        · sshd 随 adb / SSH 会话结束被杀 -> 手机失联
        · sshd 若在 runas_app 上下文里启动 -> /storage/emulated/0 不可读，
          挂载出来是空盘

      实现在 ensure_phone.py（需要 paramiko）。这里只做调度。
    #>
    $py = Find-Python
    if (-not $py) {
        Write-Warn '找不到 Python，无法运行 ensure_phone.py'
        Write-Info '装一个带 paramiko 的 Python，或直接在手机 Termux 里执行：'
        Write-Info '  bash ~/.termux/boot/start-sshd'
        return
    }

    $ensure = Join-Path $Script:ScriptRoot 'ensure_phone.py'
    if (-not (Test-Path $ensure)) {
        Write-Warn "找不到 $ensure"
        return
    }

    $pyArgs = @($ensure)
    if ($HostIP) { $pyArgs += @('--host', $HostIP) }
    if (-not $HostIP) { $pyArgs += '--all' }

    # 编码对齐：Python 默认按 UTF-8 输出，而本机控制台代码页是 936(GBK)，
    # PowerShell 捕获子进程输出时按 GBK 解码 -> 中文乱码。
    # 正解是让 Python 按控制台实际代码页输出，而不是改 [Console]::OutputEncoding
    # （改后者会把 PowerShell 自己写向 GBK 控制台的中文也一起弄乱）。
    $oldEnc = $env:PYTHONIOENCODING
    $cp = 0
    try { $cp = [Console]::OutputEncoding.CodePage } catch { }
    $env:PYTHONIOENCODING = switch ($cp) {
        936  { 'gbk' }
        950  { 'big5' }
        932  { 'shift_jis' }
        949  { 'cp949' }
        1252 { 'cp1252' }
        default { 'utf-8' }
    }

    Write-Step '确保手机 sshd 可用（修复配置 / 重启脱离会话 / 纠正上下文）'
    & $py @pyArgs

    $rc = $LASTEXITCODE
    $env:PYTHONIOENCODING = $oldEnc

    if ($rc -ne 0) {
        Write-Warn '部分手机未能就绪（详见上方输出）'
    }
}

# =====================================================================
#  入口
# =====================================================================

try {
    switch ($Action) {
        'doctor' { Invoke-Doctor }
        'setup'  { Invoke-Setup }
        'scan'   { Invoke-Scan }
        'mount'  { Invoke-Mount }
        'unmount' { Invoke-Unmount }
        'status' { Invoke-Status }
        'ensure' { Invoke-Ensure }
        'all'    { Invoke-Doctor; Invoke-Scan; Invoke-Ensure; Invoke-Mount -All }
    }
} catch {
    Write-Host
    Write-Err $_.Exception.Message
    if ($_.ScriptStackTrace) {
        Write-Host $_.ScriptStackTrace -ForegroundColor DarkGray
    }
    exit 1
}
