---
name: phone-sshfs-mount
description: 把 Android 手机（Termux + SSH）挂载为 Windows 本地磁盘盘符，支持多台手机同时挂载。当用户提到「手机挂载到电脑」「手机当云盘/移动硬盘」「把手机存储变成 Z 盘」「手机存储挂载」「Android 挂载盘符」「多台手机同时挂载」「手机变 Linux 节点」「phone mount to Windows」时使用本技能。
agent_created: true
---

# 手机存储挂载为 Windows 磁盘（多设备）

将 Android 手机（需已装 Termux 并开启 sshd）的内部存储，通过 SFTP 挂载成
Windows 盘符，像 U 盘一样拖拽读写。支持多台手机同时挂载，每台一个盘符。

## 何时使用

- 想把手机存储当私人云盘，直接在资源管理器里读写
- 有多台手机/平板需要同时接入
- 需要在电脑上访问手机里的照片、文档、下载内容

不适用：需要手机侧执行程序（那是 `proot-distro` + SSH 的场景，本技能可作通道）。

## 架构与关键约束

本技能基于 **rclone + WinFsp**，不是 SSHFS-Win。原因（均已实测）：

| 约束 | 说明 |
|---|---|
| SSHFS-Win `svc` 模式**无法多实例** | 它注册的 Windows 服务名固定为 `sshfs`，第二个实例报 `0x80070050`。这是多手机支持的硬障碍。 |
| rclone 每进程独立挂载 | 每台手机一个 rclone 进程 + 一个盘符，天然支持并行 |
| rclone **不认非 ASCII 路径** | 密钥/config 放在含中文的路径会报 "filename, directory name, or volume label syntax is incorrect"，运行目录必须是纯 ASCII |
| rclone `key_file` 需 PEM 私钥 | OpenSSH 新格式（`BEGIN OPENSSH PRIVATE KEY`）不被接受，需转 PEM |
| 挂载**依附启动进程** | 父进程退出则盘符消失，必须用 `Start-Process` 让 rclone 独立存活 |
| Windows 写入需 vfs 缓存 | 缺少 `--vfs-cache-mode minimal` 会报 "Can't read and write to file" |
| 端口探测不能"睡固定时间" | `ConnectAsync` 是异步的，固定睡 900ms 再看 `Connected` 会漏掉慢响应的手机。必须等任务真正结束（`Task.WaitAll`），且 `WaitAll` 返回 bool 要加 `[void]` |
| Termux 用户名不能写死 | Android uid 形如 `u0_aXXX`，每台设备/每次重装都不同。写死会导致换机就 `Permission denied`。必须先用任意用户名连入再 `id -un` 探测 |
| 国产 ROM 会冻结 Termux | MIUI 等省电策略冻结整个 Termux 进程时，watchdog 也停摆。需四层保活 + 系统白名单，见 `references/phone-prep.md` |
| **sshd 必须在 Termux 应用上下文里启动** | 用 `adb shell run-as` 拉起的 sshd 落在 `runas_app` 域，**`/storage/emulated/0` 权限被拒**，挂载出来是空盘。正确上下文是 `untrusted_app` |
| **`pgrep -x sshd` 在 Termux 上无效** | 进程 comm 带完整路径，`-x` 精确匹配匹配不上；`runsv` 托管时 argv[0] 又只有 `sshd`。必须逐个读 `/proc/<pid>/cmdline` 判断 |
| **rclone 挂载进程会随调用方退出而被回收** | `Start-Process` 起的进程仍在调用方进程树里。必须用 WMI `Win32_Process.Create` 创建（父进程是系统服务 WmiPrvSE） |
| **★ 关掉终端窗口盘符就掉线** | rclone 是控制台程序，WMI 启动时若不带启动参数会配一个**可见控制台**（Win11 由 WindowsTerminal 承载）；点 X 关掉 → `CTRL_CLOSE_EVENT` → rclone 被杀。必须传 `ProcessStartupInformation`：`ShowWindow=0` + `CreateFlags=8`(DETACHED_PROCESS)。`CREATE_NO_WINDOW` 会被 WMI 拒绝（返回 21）。详见 `references/troubleshooting.md` 第七章 |
| **★ 资源管理器「断开连接」对 WinFsp 盘无效** | `--network-mode` 把卷伪装成网络盘（DriveType=4，`net use` 显示 `\\server\<型号>`），`WNetGetConnection` 能查到，但右键「断开连接」调用的 `WNetCancelConnection2` 返回 **2250 ERROR_NOT_CONNECTED** —— WinFsp.Np 不实现 `NPCancelConnection`，点了毫无反应。系统动词是 shell 动态生成、注册表里没有项，`ProgrammaticAccessOnly` 也隐藏不掉。用 `install_shell_menu.ps1` 另注册一个可用菜单项 |
| **★ `--network-mode` 不能省** | 对照实测：去掉它（固定盘）后写/读正常，但**删除文件必失败**（立刻删、等 6 秒再删都是 ACCESS_DENIED）；网络盘形态写/读/删全部正常。代价只是多一个无效的系统菜单项 |
| **`--file-perms 0777` / `--vfs-cache-mode writes` 会让连写都被拒** | 本机 rclone 1.75.2 + WinFsp 下，只有「默认权限 + `minimal`」这一组可用，别自作主张优化 |
| **★ 挂载探针文件名必须每次随机** | 改成固定名后，`--vfs-cache-mode minimal` 缓存里会累积同名对象，之后对同名文件的写入被 WinFsp 拒绝 → **盘明明可用却被判挂载失败，整批设备全挂不上**。删除探针失败也必须忽略（刚写入的文件 WinFsp 常返回 ACCESS_DENIED，不能据此判失败）。见 `references/troubleshooting.md` 第八章 |
| **开机后 sshd 有几十秒延迟** | Termux:Boot / `runsv` 拉起 8022 需要时间，刚开机就双击会漏挂。`mount` 在「发现数 < 已登记数」时等 10 秒重扫一轮并合并结果 |
| **Termux 存储权限会被系统撤** | 进程 `Groups` 缺 `1015(sdcard_rw)` 时 `/storage/emulated/0` 报 `permission denied`，**SELinux 上下文正确也没用**（这是权限不是上下文）。`pm grant` 在 app 进程里会被拒。SSH 里跑 `echo y \| termux-setup-storage` 触发手机上的授权框，点「允许」即可恢复 |
| **`.ps1` 必须 UTF-8 BOM** | PowerShell 5.1 按 GBK(936) 读无 BOM 的中文脚本，中文乱码会吞掉引号、导致解析失败；`.vbs`/`.cmd` 则保持纯 ASCII |

## 执行流程

### 1. 一次性环境准备

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\PhoneMount.ps1 setup
```

会安装 rclone 与 WinFsp、生成 SSH 密钥，并打印需要粘贴到手机的公钥。

### 2. 手机端部署（每台手机做一次）

把 `scripts/setup_phone.sh` 与 `scripts/ensure_sshd.sh` **一起**传到手机 Termux 执行：

```bash
bash setup_phone.sh --pubkey "ssh-ed25519 AAAA... user@host"
```

脚本完成：安装 openssh → 生成主机密钥 → 写入公钥 → 配置 sshd（含 sftp 子系统）
→ 部署 Termux:Boot 保活 → 生成 `~/.phone-id` 设备身份文件 → 申请存储权限 → 启动 sshd。

存储权限必须在手机上手动点「允许」（`termux-setup-storage`），无法绕过。

> **务必在手机 Termux 里直接运行**。若经由 `adb shell run-as` 执行，脚本会检测到
> `runas_app` 上下文并给出警告 —— 那样起的 sshd 读不到手机存储。

### 3. 确保手机在线（可选但推荐）

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\PhoneMount.ps1 ensure
```

会逐台检查 sshd 是否活着、SELinux 上下文是否正确，必要时自动修复：
配置损坏自动重建、看门狗用 `setsid` 脱离会话重启、上下文错误则走
「ADB + Termux tmux server」通道在正确上下文重启 sshd。

### 4. 扫描与挂载

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\PhoneMount.ps1 scan
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\PhoneMount.ps1 mount
```

**已知 IP 时直接挂那台（更快，不用扫全网段）**：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\PhoneMount.ps1 mount -HostIP 192.168.1.101
```

`-HostIP` 只探这一个地址，且**只挂这一台**（不带 `-All` 时不会误挂其他设备）。

其他子命令：`doctor`（查依赖）、`status`（看挂载）、`unmount`（卸载）、
`ensure`（修手机 sshd）、`all`。

### 5. 日常用法：挂载 / 断开完全由用户掌控（2026-11-10 定型）

**挂载**：双击桌面 `手机挂载\后台挂载_无窗口.vbs`（或技能里的
`scripts\mount_silent.vbs`）。它会扫描全网段，**把所有开机能连上的手机
全部挂上**，全程零窗口。已挂载且可写的设备会保持不动（不会闪断），
只补挂缺失的；开机后 sshd 延迟上线时会自动重扫一轮。

**断开**：在任意盘符上点右键 → **`断开手机挂载(&D)`**。菜单项由
`scripts\install_shell_menu.ps1` 注册到 `HKCU\...\Drive\shell`（无需管理员），
点击后 `unmount_silent.vbs` 静默按盘符反查设备、停掉对应 rclone、等盘符消失，
其它盘不受影响。

> ⚠️ 网络盘形态下右键还会有 Windows 自带的 **`断开连接(&D)`**，那个是**无效的**
> （`WNetCancelConnection2` 返回 2250）。请点 `断开手机挂载`，别点它。
> 系统动词是 shell 动态生成的，实测 `ProgrammaticAccessOnly` 隐藏不掉。

**挂回**：再双击一次静默入口即可。菜单命令走的是 `unmount -Drive <盘符>`，
`-Drive` 在 `mount` 动作里是「指定盘符」，在 `unmount` 动作里是「按盘符反查设备」。

**结果核查**：每次挂载写 `桌面\手机挂载\挂载结果.txt`
（另存一份到 `C:\ProgramData\PhoneMount\last_mount_result.txt`），
列出各盘符状态、失败原因以及「已登记但本次未上线」的设备（Podroid 会提示
需打开 App 启动 VM）。启动记录在 `%TEMP%\phonemount_last.log`，
逐设备日志在 `C:\ProgramData\PhoneMount\logs\`。

- 日常挂选用静默 VBS；`mount_phone.cmd` / `桌面\手机挂载\mount_phone_new.cmd`
  是**带输出的调试入口**：跑完 `pause` 停留，用于核对每台结果和
  「成功挂载 N 台」汇总。**用户 2026-11-10 明确要求保留窗口，不要再以
  「避免任务栏窗口」为由删掉 pause。** 技能版仅在无参数双击时暂停，
  带参数（`status` / `unmount` / `-HostIP`）的脚本化调用不暂停。
- 关掉任何终端窗口都**不会**再导致盘符掉线（rclone 已无控制台）。
- 手机真关机 / Wi-Fi 断开 / Podroid VM 停了，盘符仍会不可用 —— 这是网络
  文件系统的物理限制；设备回来后重跑一次挂载即可。

**一次性注册右键菜单**（新电脑分发时执行一次）：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\install_shell_menu.ps1
# 移除：加 -Uninstall
```

### 6. 人在外地：手机留家里，电脑不在同一局域网（2026-11-12 定型）

私网地址 `192.168.1.x` 只在家里路由器内有效。**不要**用端口转发或 IPv6 直连
把 8022/9922 送到公网（Podroid 曾是 `root` + 默认密码，见安全审计记录；
手机 IPv6 又是 temporary dynamic，几天就轮换）。
正确做法是**把外地电脑虚拟接进家里局域网**：家里一台常开 Linux 跑
Tailscale subnet router，宣告 `192.168.1.0/24`，外地 Surface 装客户端登录
同一账号。这样 `rclone.conf` / `devices.json` / 盘符 / 右键菜单**全部不用改**。

本机已具备的条件（2026-11-12 实测）：飞牛 NAS `192.168.1.100` = Debian 12 +
docker 28.5.2（当前用户在 docker 组，**不需要 sudo 密码**）+ `ip_forward=1` +
`/dev/net/tun` 存在；镜像用 `ghcr.nju.edu.cn/tailscale/tailscale:latest`
（Docker Hub 拉不动，这个源实测可用，v1.104.4）。干跑验证过容器能创建 TUN、
连上控制平面并打印 AuthURL。

部署脚本与完整清单在 `D:\WORK\手机挂载项目\09_远程访问_20261112\`：

- `start_tailscale_subnet.sh` —— 不带参数启动会打印 AuthURL，浏览器点一下授权；
  传 `tskey-auth-...` 则全自动。容器名 `pm-tailscale-subnet`，
  路由经 `TS_EXTRA_ARGS=--advertise-routes=... --accept-routes` 宣告。
- `verify_tailscale.sh` —— 查容器重启次数、关键环境变量、BackendState、
  宣告路由、三台手机端口。
- `远程挂载_部署清单_20261112.md` —— 完成态、光猫白名单警示、IP 自愈说明、排错、回滚。

两个脚本已同步到飞牛 `~/phonemount/`（LF 换行 + `bash -n` 校验通过）。

**2026-11-12 09:25 端到端打通（最终态）**：授权成功、`192.168.1.0/24`
已批准、`TS_USERSPACE=1`、`RestartCount=0`、状态卷 `tailscaled.state`
2450 B（登录态已持久化，以后重建容器不必再授权）；本机 peer
`AllowedIPs` 含 `192.168.1.0/24`。**判据不是 ping**（在家 ping 通可能只是
本地 Wi-Fi）：在飞牛上 `ss -tan | grep -E ':8022|:9922'` 必须看到源地址是
**192.168.1.100** 的 ESTAB，才证明流量真的经隧道由 netstack 代拨出去。
详见 `references/troubleshooting.md` 9.3。

> **★ 认证必读（2026-11-12 实测修掉）**：官方镜像 `TS_AUTH_ONCE` 默认 false
> 会在每次容器重启时强制重新登录，`TS_BOOT_TIMEOUT` 默认 60s 超时即退出并被
> `--restart` 拉起、生成新 authURL。两者叠加 = 链接每分钟轮换、永远授权不上
> （实测 14 次重启刷出 16 条链接，用户点的那条早已过期）。脚本已固定
> `TS_AUTH_ONCE=true` / `TS_BOOT_TIMEOUT=168h` / `TS_USERSPACE=1`。
> **30m 不够**：容器在用户点链接前超时重启会换 node key，授权落到旧 key 上，
> 表现为「管理页已创建节点，容器却仍 NeedsLogin」（08:27 重启 / 08:53 授权
> 的实测事故）；168h 让 authURL 与 node key 在授权前始终不变，授权成功后
> `tailscale up` 立即返回、不会真等 7 天。
> **`TS_USERSPACE` 必须是 1**：早期改 0 用内核 TUN，在飞牛 OVS 上子网转发
> 全线不通（详见 9.3），已回退。
> 判据是 `RestartCount=0` + 链接长期不变 + 授权后 `BackendState: Running`。
> 详见 `references/troubleshooting.md` 第 9.1 / 9.3 节。

**关键坑**：

1. `-HostIP` 已支持**逗号分隔多 IP**（`Get-ScanTargets` 显式分支拆分），
   供 /32 路由下按 `devices.json` 直连；`-AutoMode` 判为外地时走的就是
   这个快速路径。传单个 IP 时行为与旧版完全一致。
2. 默认宣告 **/24** —— 家里全网段扫描能工作，也支撑远程模式的 IP 自愈。
   若外地 Wi-Fi 也是 `192.168.1.0/24`（酒店常见），改宣告三条 **/32**
   （`PHONEMOUNT_ROUTES` 环境变量）；`Test-TailscaleSubnetRoute` 已同时
   兼容 /24 与 /32 路由，自动模式不用改。
   ⚠️ **更正 09:37 之前的两处臆断**：
   ① `Test-TcpPort` 是并发 `WaitAll(2500ms)`，254 个地址不是排队等超时；
   实测经隧道扫家庭 /24 仅 **11.7 s**（本地 13 s），并不慢。
   ② 真正的问题是 `Get-LocalIPv4` 在外地返回**酒店网段**，不带
   `-HomeSubnet` 的全网段扫描会扫错地方，永远找不到家里的手机。
   所以远程扫描必须带 `-HomeSubnet`；`-AutoMode` 判为外地后会自动走这条，
   两个桌面入口现在都传 `-AutoMode`，双击哪个都一样。
3. **不需要静态 DHCP 绑定**（09:37 用户确认光猫 H2-2 无此功能）。
   远程入口已做成闭环：按 `devices.json` 登记 IP 快速直连 → 少找一台就
   自动扫「家里网段」（`-HomeSubnet`，从登记 IP 推断前三段）→ 把新 IP
   写回 `devices.json` / `rclone.conf`。实测把一台登记 IP 故意改成错的，
   16.2 s 内自动扫回并写回，三台照常挂上。VBS 里不再硬编码 IP。
   MAC 表与可选的手机端静态 IP 加固见部署清单；手机用 Wi-Fi 随机 MAC，
   别「忘记此网络」。详见 `troubleshooting.md` 9.5。
4. 外地网络若屏蔽 UDP，Tailscale 回落 DERP 加密中继。**10:0x 实测
   `MIFI-001826`（仅 IPv4）下中继长连接被 NAT 清掉、数据面会断**；
   10:21 换带 IPv6 的蜂窝热点后 IPv6 直连 21 ms 稳定、五条硬判据全过。
   所以「能通，只是慢」不是默认结论，判路径看 `active; direct` 还是
   `active; relay`，见第 7 条 / 9.6 / 9.7。
5. 手机长期插电 + Wi-Fi 休眠设「永不」+ Podroid VM 保持运行。
6. **`--accept-routes` 在家/外地要求相反**：Windows 客户端该开关持久化，在家
   开着会让本地 `192.168.1.0/24` 也绕道 NAS 容器（容器一挂家里全断），外地
   没开则永远连不上。**2026-11-12 起已全自动**：`PhoneMount.ps1` 的
   `-AutoMode` 先撤销子网路由、从纯本地链路探活登记手机的 SSH 端口；
   探得到 = 在家（关路由、本地直连），探不到 = 外地（自动拉起 Tailscale
   服务/连接、开子网路由并回探手机端口）。桌面两个 VBS 与调试 `.cmd`
   都只传 `mount -AutoMode`，双击任意一个即可，不再需要用户挑入口。
   判定依据写进 `挂载结果.txt` 的「自动判定」行；模式变化或 Tailscale
   被重新拉起时强制重挂，避免僵尸盘。详见 6.1 / `troubleshooting.md` 9.8。
   `-RemoteMode` 保留为手工强制外地的逃生口。
   ★ 2026-11-22 补：手工 `-RemoteMode` 现在也写 `last_network_mode.txt`，
   否则手工切到 Remote 后再点自动入口会误判「模式没变」而保留隧道会话。
7. ✅ **真跨网验证已通过（2026-11-12 10:21）**：Surface 连 `iPhone 17`
   蜂窝热点（`172.20.10.8`），IPv6 P2P 直连 21 ms；五条硬判据全过——
   /24 路由指向 Tailscale 接口、`tailscale ping` 有 pong、SSH 到
   `100.64.0.3:51234` 成功、三盘写文件等 12 s 后从手机侧 `cat` 读回且
   rclone 日志 `upload succeeded`、三条 rclone ESTABLISHED 会话，删除也同步。
   此前 10:0x 在 `MIFI-001826`（仅 IPv4 / DERP 中继）上的失败是**该网络 NAT
   维持不住中继长连接**，不是方案不成立；详见 `troubleshooting.md` 9.7。
   但**三个会伪造成功的判据仍要警惕**：VFS 缓存让「中文写读删」看起来通过、
   `TcpClient.BeginConnect + WaitOne` 假阳性、换网后旧 rclone 会话已死但
   幂等判断仍「保持」（已修：`last_local_ip.txt` + `$Script:ForceRemount`；
   `-AutoMode` 又把「模式变化 / 重新拉起 Tailscale」并入强制重挂条件）。
   硬判据见 9.6，**别用托盘 / `BackendState` / ping 代替验证**。

### 6.1 一键自动模式（2026-11-12 新增，用户只需双击一次）

`PhoneMount.ps1 mount -AutoMode` 的完整流程（`Resolve-AutoNetworkMode`）：

1. 读 `devices.json` 得到登记 IP / 端口，并从 IP 推断家里网段。
2. **先把 `--accept-routes` 关掉**，等 /24（或 /32）路由真正撤销 —— 否则
   人在外地、路由残留时，本地探活会经隧道「假成功」而被误判成在家。
3. 对登记的 `(IP, 端口)` 做可靠 TCP 探活（`Test-TcpPort`：
   `ConnectAsync` + `IsCompleted && Connected`，不是会假阳性的
   `BeginConnect/WaitOne`）。
4. 判定（`Get-AutoModeDecision`，纯函数便于回归）：
   `≥2 台可达 → 在家`；`1 台 + 本机 IP 与网关都在家网段 → 在家`；
   `1 台但不在家网段 → 外地（保守）`；`0 台 → 外地`。
   本机网段只作弱辅助，因为外地热点常复用 `192.168.1.0/24`。
5. 在家：`--accept-routes=false`，本地直连扫描，不依赖飞牛容器。
   外地：`Ensure-TailscaleReady` 逐级确认 —— 服务未运行则 `Start-Service`、
   已登出则打开托盘界面提示用户完成一次认证（**这一步脚本无法代替登录**）、
   `WantRunning=false` 则 `tailscale up`（无参数，不改其它设置）、
   开 `--accept-routes=true` 并等路由出现、最后经隧道回探手机端口。
6. 模式写入 `C:\ProgramData\PhoneMount\last_network_mode.txt`；
   模式变化或重新拉起过 Tailscale → `$Script:ForceRemount=$true`，
   跳过幂等「保持」，避免旧 SFTP 会话变成僵尸盘。

**边界，别误解**：在家时脚本只是让流量**不走隧道**（关子网路由），
并不会停用/卸载 Tailscale 服务 —— 服务是 `Automatic`，留着无害，
也不影响以后出门自动连接。外地能否连上仍取决于
「飞牛开机 + subnet router 容器在跑 + 三台手机在线 + Tailscale 保持登录」；
节点密钥默认 180 天过期，到期需交互式重新认证。

**数据边界**：控制平面在第三方但只管密钥分发与打洞，**不接触数据**；数据平面
是 WireGuard 端到端加密，DERP 只能转发密文、无法解密。不算「把数据上传到云主机」，
但确实多了账号授权这一层信任边界。

## 耗时基线（2026-11-04 实测，含优化前后）

| 场景 | 耗时 | 说明 |
|---|---|---|
| **已知 IP 挂单台** | **6.0 – 7.0 s** | 日常推荐路径 |
| 全网段 scan + 挂两台 | 16.1 s | 扫 253 个地址约 13 s |
| `ensure`（修手机再挂） | 19.8 s | 含 Python 子进程启动 |
| PowerShell 冷启动 | ~1.9 s | 每次调用都有 |

**优化前是 22.1 s**，三处改动压到 6~7 s：

1. `Get-ScanTargets` —— 给了 `-HostIP` 时**不再并入 /24 网段扫描**
   （原来显式 IP 只是"额外加一个"，全网段照扫，白花 13 s；
   而且会顺手把别的设备也挂上）
2. `Get-PhoneIdentity` —— 3~4 次串行 SSH 合并成**一次**
   （用户名 + host key + phone-id + 型号，用 `###X###` 分隔符分段）
3. `Mount-Device` 等待循环 —— 固定 `sleep 2s` 改成
   200ms 起步的渐进等待（现为最多 20 次 / 约 17 秒；
   单台故障不能拖住整批，详见 `references/troubleshooting.md` 8.4）

## 脚本清单

| 文件 | 运行位置 | 作用 |
|---|---|---|
| `scripts/PhoneMount.ps1` | 电脑 | 主引擎：`doctor/setup/scan/mount/unmount/status/ensure/all` |
| `scripts/ensure_phone.py` | 电脑 | 编排 SSH 与 ADB 两条通道，校验并纠正上下文 |
| `scripts/setup_phone.sh` | 手机 | 一次性部署（openssh / 公钥 / sshd_config / 保活 / 身份文件） |
| `scripts/ensure_sshd.sh` | 手机 | 幂等「确保 sshd 活着」：修配置 + 拉起脱离会话的看门狗 + 自检 |
| `scripts/setup_podroid.sh` | Podroid VM | 一次性部署（写入公钥到 `/root/.ssh/authorized_keys`） |
| `scripts/mount_silent.vbs` | 电脑 | **静默双击入口**：零窗口扫描并挂载所有在线设备 |
| `scripts/install_shell_menu.ps1` | 电脑 | 一次性注册 / 移除右键「断开手机挂载」菜单（HKCU，无需管理员） |
| `scripts/unmount_silent.vbs` | 电脑 | 右键菜单的静默执行体，把 `%1` 盘符交给 `unmount -Drive` |
| `scripts/mount_phone.cmd` | 电脑 | 带输出的调试入口（可见控制台；无参双击跑完 `pause` 停留看结果，传参调用不暂停） |
| `桌面\手机挂载\远程直连_无窗口.vbs` | 电脑 | **外地唯一入口**：按 `devices.json` 直连，缺设备自动扫家里网段并写回新 IP（见第 6 节） |

## 支持的设备类型（两种，扫描时自动区分）

本技能同时支持**安卓手机直连**和**Podroid 虚拟机**两类节点。
它们协议不同，混用会认证失败，所以按端口分流：

| | **Termux（手机直连）** | **Podroid（安卓上的 Alpine VM）** |
|---|---|---|
| SSH 端口 | 8022 | **9922**（host→guest 22） |
| 用户名 | `u0_aXXX`（每机不同，实时探测） | `root`（固定） |
| SSH 实现 | OpenSSH 10.6 | **Dropbear** |
| 挂载的路径 | `/storage/emulated/0`（**手机真实存储**） | `/`（**虚拟机文件系统**） |
| 手机真实存储 | 全部可见（DCIM/下载/文档…） | **只有 Download 一个目录**（`/mnt/downloads`，9p 共享） |
| 稳定 ID | `~/.phone-id` | host key 指纹（`pd-` 前缀） |
| 初始凭据 | — | `root` / `podroid`（密码） |

**关键区别**：Podroid 挂上后看到的是一台"虚拟机的磁盘"，**不是**手机相册。
手机真实存储在 Podroid 里只通过 9p 暴露了 `Download` 一个目录
（DCIM/Camera/Pictures 全部看不到）。要完整访问手机存储仍须走 Termux。

两者可同时挂载（不同盘符），互不冲突。

**当前登记的六台**（2026-12-06 起，盘符/最新 IP 一律以 `devices.json` 为准，
DHCP 会漂移，勿凭记忆写死 IP）：
X: your-phone-model、Y: 小米 9 lite（your-phone-model）、Z: 旧 Podroid（`.19:9922`，常关机）、
W: 新 Podroid（`.11:9922`，Alpine 3.24.2，ID `pd-9af884ba19eb7472`）、
V: 荣耀20 your-phone-model（`.17:8022`，2026-12-01 加入）、
**U: your-phone-model**（`.25:8022`，Termux，`u0_aXXX`，ID `fp-b63790f4cd230ade`，
2026-12-06 加入；本机已有公钥，直接 scan+mount 即可，无需装公钥）。
新增第 4 台暴露的两个脚本 bug 与修复见 `troubleshooting.md` 9.9
（单机在线时 `+=` 崩、全段扫描漏掉慢响应 Podroid）；
新机首次接入必须先密码装公钥、验证免密后再用 `DROPBEAR_OPTS="-s"` 禁密码。

### Podroid 部署（一次性）

```bash
# 在 Podroid 的内置终端里，或先 ssh -p 9922 root@<手机IP> 上去
bash setup_podroid.sh --pubkey "ssh-ed25519 AAAA... user@host"
```

脚本会写 `/root/.ssh/authorized_keys`（去重）并修正权限
（`700` / `600`，Dropbear 权限过宽会拒绝加载该文件）。

之后 `scan` 就能自动认出它，`mount` 会分配一个盘符。

### Podroid 的几个坑

| 坑 | 说明 |
|---|---|
| **必须用 `9922` 不是 `22`** | Android 应用没有 `CAP_NET_BIND_SERVICE`，绑不了 <1024 的端口 |
| **VM 必须处于运行状态** | Podroid App 停了 → 端口关闭 → 盘符失效 |
| **首次启动慢** | Dropbear 要生成 RSA/ECDSA/ED25519 主机密钥，低端机 15~60 秒；之后不再生成 |
| **AVF 硬件加速是 Pixel 独占** | 需要 pKVM（Pixel 8+）。其他机型只能 QEMU 软件模拟（5~20 倍慢）或 v1.3.0 新增的 UML 后端 |
| **Android 12+ 会杀后台 VM** | QEMU 被系统 SIGKILL（exit 137）。官方给的三条 `adb shell device_config` 可永久关闭 |
| **Downloads 共享可能崩 VM** | 部分 ARMv9.2 机型（含 Pixel 10）的 9p worker 会崩，关闭 Downloads sharing 即可 |
| **9p 只暴露 Download** | 不是整个 `/storage/emulated/0` |

## 设备识别机制（换 IP 也不丢盘符）

手机端 `~/.phone-id` 存有稳定的随机设备 ID；缺失时回退到 SSH host key 指纹。
两者在 DHCP 换 IP、手机重启后都保持稳定，因此盘符绑定不会丢。

手机端身份文件格式：

```
user=u0_aXXX
model=your-phone-model
id=<16字节随机十六进制>
fp=SHA256:...
port=8022
```

**Termux 用户名必须实时探测**（`Get-TermuxUser`）：Termux sshd 不校验你填的
用户名（只校验公钥），所以能先用任意用户名连进去，再 `id -un` 取真实值。
这是换机/重装后仍能挂载的前提。

## scan 的三种设备状态

`scan` 不会把"认不出的设备"静默丢掉，而是用 `Get-SshAuthStatus` 区分：

| 状态 | 含义 | 用户动作 |
|---|---|---|
| 正常列入表格 | 公钥已授权 | 无 |
| `denied` | 端口通但公钥未授权 | 在该设备上执行 `setup_phone.sh --pubkey ...` |
| `unreachable` | 端口通但 SSH 握手失败 | sshd 未启动，或重装后密钥已变 |

## 手机端保活（四层，缺一层长时间后必掉线）

1. `~/.termux/boot/start-sshd` —— 15 秒轮询，sshd 一挂立刻拉起
2. `termux-wake-lock` —— 阻止 CPU idle，避开 idle killer
3. `termux-job-scheduler --period 900000` —— Android 系统定时唤醒，
   即使 Termux 进程被冻结也能复活 sshd
   ⚠️ **依赖 `com.termux.api`**。没装 api 时 `termux-job-scheduler` 会**无限阻塞**
   （不是报错退出），调用前必须先 `pm list packages | grep com.termux.api` 判断，
   并给调用加 `timeout 15`。详见 troubleshooting 5.10。
4. **系统级白名单**（必须用户手动，脚本无法代替）：MIUI 的
   「应用管理 → Termux → 省电策略 → 无限制」+「自启动」+ 最近任务加锁

详细操作路径见 `references/phone-prep.md`。

## USB 数据线：只在部署时需要，日常挂载完全不需要

**结论：手机接上 WiFi 即可，数据线可以拔掉。**

实测依据（2026-11-04，9 lite + your-phone-model 双机）：

| 通道 | 用途 | 拔线后 |
|---|---|---|
| **WiFi / SFTP**（rclone → `:8022`） | **全部实际数据流量** | 不受影响，照常读写 |
| USB / ADB | 仅部署期：授权公钥、修复 sshd_config、纠正 SELinux 上下文 | 失效，但已部署好的机器不再需要 |

验证方式（可自行复核）：
- `netstat -ano | findstr 8022` 可见 rclone 的 TCP 连接是
  `192.168.1.105:55548 → 192.168.1.101:8022`，即**局域网 IP**，不经 USB。
- 拔掉 USB 后 ADB 设备列表为空，但 SSH 登录、盘符枚举、
  文件读写全部照常。

拔线后仍需注意的三件事：

1. **手机重启后能否自愈** —— 依赖 `Termux:Boot` 应用（两台都已安装）
   + `~/.termux/boot/start-sshd`。看门狗必须以 `setsid` 脱离会话运行，
   实测 PPID=1 才是真的常驻。
2. **IP 会变** —— 手机重连 WiFi 后 IP 可能改变。rclone.conf 在每次
   `mount` 时按 `devices.json` 重写，跑一次 `PhoneMount.ps1 mount`
   即可；**盘符不会变**（靠 `~/.phone-id` 设备身份绑定）。
3. **MIUI 冻结** —— 长时间息屏/待机仍可能被省电策略冻结 Termux。
   手机端保活第 4 层（系统白名单）必须手动开，脚本代替不了。

## 目录约定

| 路径 | 用途 |
|---|---|
| `C:\ProgramData\PhoneMount\` 或 `%PHONE_MOUNT_HOME%` | 运行目录（**必须纯 ASCII**） |
| `…\rclone.conf` | 每台手机一个 `ph_<设备ID>` remote 段 |
| `…\devices.json` | 设备登记表（设备 ↔ 盘符绑定） |
| `…\keys\id_ed25519` | rclone 使用的 PEM 私钥 |
| `…\logs\rclone_<设备ID>.log` | 每个挂载的 rclone 日志 |

### 项目文件布局（2026-11-11 整理后，取代 11-04 旧布局）

| 位置 | 内容 |
|---|---|
| `~/.workbuddy/skills/phone-sshfs-mount/` | **唯一真源**，WorkBuddy 固定从此加载，不能搬走。改这里，改完重新打包分发物 |
| `桌面\手机挂载\` | **桌面只留这一个文件夹**：日常双击入口（`后台挂载_无窗口.vbs`、`远程直连_无窗口.vbs`、`mount_phone_new.cmd`、`mount_status_new.cmd`、`挂载结果.txt`） |
| `D:\WORK\手机挂载项目\` | 项目归档总目录（115 个文件 / 172 MB，索引见 `00_目录说明.txt`） |
| `…\01_skill_snapshot_20261111\` | 技能包快照（非真源） |
| `…\02_dist_green\` ~ `05_history\` | 绿色分发包 1.0.0、旧 SSHFS 方案、文档、早期脚本 |
| `…\06_MiPhone_Linux_Node\` | 手机转 Linux 方案书 |
| `…\07_src_phone_node\` | **开发源码 + 回归测试 + Termux 三件套 APK**（原 `D:\WORK\phone_node` 已移入） |
| `…\08_backup_20261104\` | 11-04 整理前完整备份 |
| `…\09_远程访问_20261112\` | Tailscale 远程挂载脚本与部署清单（见第 6 节） |
| `C:\ProgramData\PhoneMount\` | 运行时数据（登记、密钥、rclone.conf、日志），**不能动** |

桌面 `PhoneMount_Project\` 与 `MiPhone_Linux_Node\` 原件已于 2026-11-11
移入回收站，D 盘有逐文件 SHA256 校验过的完整副本。

**运行目录（ProgramData / .pmdata）必须纯 ASCII**：中文目录名会让 cmd 的
`for /d` 通配符匹配失败，且 rclone 对非 ASCII 路径会直接报错。
归档目录用中文不影响，因为脚本不直接解析它们。

## 排错

见 `references/troubleshooting.md`（含 rclone/PowerShell/SSHFS-Win/编码四大类坑）。
设备准备见 `references/phone-prep.md`，多设备规划见 `references/multi-device.md`。

## iPhone（iOS）能不能挂载？

**未越狱的 iPhone 做不到「完整存储当网盘」** —— 这是 iOS 沙盒的硬限制，不是工具问题：
- Windows 资源管理器只能看到 `DCIM`（照片视频），靠 PTP 协议，仅此一格
- AFC 协议只开放各 App 的 `Documents` 沙盒区，不是整个存储
- **rclone 60+ 后端里没有 AFC/PTP/Apple**（实测 v1.75.2）→ 不存在 rclone 直连 iPhone 的路径

2026 年越狱现状：iPhone X 及更早（A11 及以下）可用 palera1n（checkm8 是 BootROM
漏洞，苹果无法修补）；**iPhone XR 及更新在 iOS 17/18/26/27 均无公开越狱**。

本项目**当前不支持 iPhone**。完整评估、四条路径对比、以及「若日后要做」的
最小改动清单，见 `references/iphone-feasibility.md`。

## 用户交付注意

- **脚本必须存为 UTF-8 with BOM**：PowerShell 5.1 按系统 ANSI 码页读无 BOM 文件，
  中文变乱码后引号配对失败，解析器直接崩溃（表现为"意外的标记"）。
- **启动器 .bat 用纯 ASCII**：cmd 对中文路径与代码页敏感，中文会导致闪退。
- 挂载盘符需在**普通用户会话**下建立，管理员映射的盘在资源管理器不可见。
