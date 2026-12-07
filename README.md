# phone-sshfs-mount

把 Android 手机（Termux）挂载成 **Windows 本地磁盘盘符**，像 U 盘一样拖拽读写。支持多台手机同时挂载，在家直连、外地走组网自动切换。

```
手机存储 ──SFTP/8022──▶ rclone ──WinFsp──▶ Windows 盘符 X: / Y: / Z:
```

任何 Windows 软件都能直接读写这个盘 —— Word、剪辑软件、备份脚本、拖拽。**不是网页上传下载，是文件系统级集成。**

---

## 为什么不用现成方案

| 方案 | 问题 |
|---|---|
| SSHFS-Win | `svc` 服务模式**无法多实例**（服务名固定为 `sshfs`，第二个实例报 `0x80070050`）。多手机支持是硬障碍 |
| FileBrowser / 各类网页网盘 | 只是**应用层入口**，软件无法直接读写路径，本质还是"上传下载" |
| Samba / SMB | Android 端配置繁琐、权限坑多、中文路径易出问题 |
| **rclone + WinFsp** | ✅ 每进程独立挂载，天然多实例；纯用户态、无需 root |

---

## 特性

- **多设备并行**：每台手机独立盘符，登记表 `devices.json` 自动分配
- **免 Root、免刷机**：只用 Termux + SSH
- **开箱自启**：`Termux:Boot` + `runsv` 托管，开机自动拉起 sshd
- **在家 / 外地自动切换**：双击一次即可，检测到不在家网段就自动走 Tailscale 组网
- **IP 漂移自愈**：DHCP 变了会自动重扫并更新登记表
- **国产 ROM 保活**：针对 MIUI 等省电策略冻结 Termux 的问题做了四层保活
- **不依赖 VPN 客户端也能用**：`--network-mode` 让 WinFsp 卷呈现为网络盘形态，删除等操作正常

---

## 安装

### 1. 电脑端

需要 [WinFsp](https://winfsp.dev/rel/) 和 [rclone](https://rclone.org/)（Windows 版安装即可）。

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\PhoneMount.ps1 setup
```

该命令会生成 SSH 密钥对，并打印需要添加到手机的**公钥**。

### 2. 手机端

安装 [Termux](https://f-droid.org/packages/com.termux/)，然后把 `scripts/setup_phone.sh` 传到手机执行：

```bash
bash setup_phone.sh
```

它会：装好 `openssh`、写入公钥、配置 `~/.ssh/authorized_keys`、开启存储权限、注册开机自启。

> Android 9+ 建议从 **GitHub** 装 Termux，F-Droid 直连常失败。`Termux:Boot` 同理。

### 3. 安装成 WorkBuddy 技能（可选）

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\install_skill.ps1
```

脚本会把技能目录复制到 `%USERPROFILE%\.workbuddy\skills\phone-sshfs-mount\`。

---

## 使用

```powershell
# 扫描局域网内的手机
.\scripts\PhoneMount.ps1 scan

# 挂载全部已登记设备
.\scripts\PhoneMount.ps1 mount -All

# 自动模式：在家直连，外地自动走组网
.\scripts\PhoneMount.ps1 mount -AutoMode

# 查看状态 / 卸载
.\scripts\PhoneMount.ps1 status
.\scripts\PhoneMount.ps1 unmount -All
```

桌面双击入口：`assets\mount_phone_new.cmd`（自动模式）、`assets\mount_status_new.cmd`（状态）。

### 外地访问（组网）

家里需要一台常在线设备跑 Tailscale 子网路由器，宣告 `192.168.1.0/24`：

```bash
docker run -d --name pm-tailscale-subnet \
  --privileged --net=host --cap-add=NET_ADMIN \
  -v /var/lib/tailscale:/var/lib/tailscale \
  -e TS_AUTHKEY=tskey-auth-xxxx \
  -e TS_SUBNET_ROUTES=192.168.1.0/24 -e TS_USERSPACE=1 \
  ghcr.nju.edu.cn/tailscale/tailscale:latest
```

> 注意：光猫需要放行，否则回程包找不到路。`-AutoMode` 会自动判断在家/在外并切换路由。

---

## 实战踩坑记录（重点）

这个项目最大的价值不是脚本本身，而是**那些只有真跑过才会知道的坑**。完整记录见 `references/troubleshooting.md`（1170 行），这里列最关键的：

### 挂载层

- **关掉终端窗口盘符就掉线** —— rclone 是控制台程序，WMI 启动时若不带启动参数会配一个**可见控制台**，点 X 关掉就触发 `CTRL_CLOSE_EVENT` 杀掉 rclone。必须传 `ProcessStartupInformation`：`ShowWindow=0` + `CreateFlags=8`(DETACHED_PROCESS)。注意 `CREATE_NO_WINDOW` 会被 WMI 拒绝（返回 21）。
- **去掉 `--network-mode` 后删除文件必失败** —— 固定盘形态写/读正常，但删除立刻 `ACCESS_DENIED`（等 6 秒再删也一样）。网络盘形态写/读/删全部正常。代价只是多一个无效的系统菜单项。
- **资源管理器「断开连接」点了没反应** —— `--network-mode` 下 `WNetCancelConnection2` 返回 `2250 ERROR_NOT_CONNECTED`，因为 WinFsp.Np 不实现 `NPCancelConnection`。系统动词是 shell 动态生成的，注册表里没有项，`ProgrammaticAccessOnly` 也隐藏不掉。用 `scripts/install_shell_menu.ps1` 另注册一个可用菜单项。
- **挂载探针文件名必须每次随机** —— 改成固定名后 `--vfs-cache-mode minimal` 缓存里会累积同名对象，之后对同名文件的写入被 WinFsp 拒绝 → **盘明明可用却被判挂载失败，整批设备全挂不上**。删除探针失败必须忽略（刚写入的文件 WinFsp 常返回 `ACCESS_DENIED`）。
- **rclone 不认非 ASCII 路径** —— 密钥/config 放在含中文的路径会报 "filename, directory name, or volume label syntax is incorrect"，运行目录必须是纯 ASCII。
- **rclone `key_file` 需 PEM 私钥** —— OpenSSH 新格式（`BEGIN OPENSSH PRIVATE KEY`）不被接受，要先转 PEM。
- **`--file-perms 0777` / `--vfs-cache-mode writes` 会让连写都被拒** —— 只有「默认权限 + `minimal`」这一组可用，别自作主张优化。

### 手机端

- **sshd 必须在 Termux 应用上下文里启动** —— 用 `adb shell run-as` 拉起的 sshd 落在 `runas_app` 域，`/storage/emulated/0` 权限被拒，挂载出来是**空盘**。正确上下文是 `untrusted_app`。
- **Termux 用户名不能写死** —— Android uid 形如 `u0_aXXX`，每台设备/每次重装都不同，写死就换机即失败。必须先用任意用户名连入再 `id -un` 探测（Termux 的 sshd 不校验用户名、只校验公钥）。
- **Termux 存储权限会被系统撤** —— 进程 `Groups` 缺 `1015(sdcard_rw)` 时 `/storage/emulated/0` 报 `permission denied`，**SELinux 上下文正确也没用**（这是权限不是上下文）。SSH 里跑 `echo y | termux-setup-storage` 触发手机授权框。
- **国产 ROM 会冻结 Termux** —— MIUI 等省电策略冻结整个 Termux 进程时，watchdog 也停摆，需要四层保活 + 系统白名单。
- **`pgrep -x sshd` 在 Termux 上无效** —— 进程 comm 带完整路径，`-x` 精确匹配匹配不上；`runsv` 托管时 argv[0] 又只有 `sshd`。必须逐个读 `/proc/<pid>/cmdline` 判断。

### 脚本层

- **`.ps1` 必须 UTF-8 BOM** —— PowerShell 5.1 按 GBK(936) 读无 BOM 的中文脚本，中文乱码会吞掉引号导致解析失败；`.vbs`/`.cmd` 保持纯 ASCII。
- **端口探测不能"睡固定时间"** —— `ConnectAsync` 是异步的，固定睡 900ms 再看 `Connected` 会漏掉慢响应的手机。必须等任务真正结束（`Task.WaitAll`），且 `WaitAll` 返回 bool 要加 `[void]`。
- **开机后 sshd 有几十秒延迟** —— `mount` 在「发现数 < 已登记数」时等 10 秒重扫一轮并合并结果。
- **`pkill -f "python main.py"` 会自杀** —— 匹配到当前命令行自身，要用 `pkill -f '^python main.py$'` 精确匹配。

---

## 文档

| 文件 | 内容 |
|---|---|
| `references/troubleshooting.md` | **踩坑全集**（1170 行），按症状索引 |
| `references/multi-device.md` | 多设备并行管理与盘符分配 |
| `references/phone-prep.md` | 手机端准备、ROM 保活、存储权限 |
| `references/iphone-feasibility.md` | iPhone 可行性分析（结论：iOS 不行，限 Android） |

---

## 目录结构

```
phone-sshfs-mount/
├── SKILL.md                      # WorkBuddy 技能定义
├── scripts/
│   ├── PhoneMount.ps1            # 主程序（doctor/setup/scan/mount/unmount/status）
│   ├── setup_phone.sh            # 手机端一次性部署
│   ├── ensure_sshd.sh            # 确保 sshd 存活
│   ├── ensure_phone.py           # 多设备批量保活
│   ├── restore_device.py         # 从 host key 备份恢复登记
│   ├── install_shell_menu.ps1    # 注册可用的「断开连接」菜单
│   └── install_skill.ps1         # 安装成 WorkBuddy 技能
├── references/                   # 深度文档
└── assets/                       # 桌面双击入口
```

---

## 贡献

发现问题或想加功能，欢迎提 Issue / PR。**尤其是踩坑补充** —— 这类经验最难自己复现，也最有价值。

## 许可证

MIT
