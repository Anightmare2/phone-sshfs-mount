# 排错手册：全部实测坑位

> 本文档记录的都是**真实踩过并定位到根因**的问题，不是理论推测。
> 每条给出：症状 → 根因 → 解法。

---

## 一、rclone 相关

### 1.1 挂载不出现 / 进程秒退

**症状**：命令行报成功，进程随后消失，盘符不存在。

**根因（两层）**：
1. rclone 的 `--network-mode` 挂载依附于启动进程的生命周期。父进程退出，
   挂载服务立刻注销。
2. **更隐蔽**：`Start-Process` 起的 rclone **仍然是调用方的后代进程**。
   Windows 本身不会杀孤儿进程，但上层（沙箱 / 作业对象 / 工具宿主）
   结束时会连带回收整棵进程树 —— 表现为「挂载瞬间成功、几秒后盘符消失」。

**解法**：用 WMI `Win32_Process.Create` 创建 rclone 进程。这样它的父进程是
系统服务 `WmiPrvSE.exe`，不在任何调用方的进程树里，谁退出都带不走它。

```powershell
$fullCmd = '"' + $RcloneExe + '" ' + $argLine   # argv 手工拼，参数含空格才加引号
$null = Invoke-CimMethod -ClassName Win32_Process -MethodName Create `
        -Arguments @{ CommandLine = $fullCmd }
```

老系统上 WMI 被禁用时可退化为 `Start-Process`（此时要求由用户的交互式
启动器调用，如桌面的 `挂载手机.cmd`）。

**诊断手段**：把最终下发的命令行写到临时文件里核对；同时用
`Get-CimInstance Win32_Process -Filter "Name='rclone.exe'"` 确认进程还在。


### 1.2 `config name contains invalid characters`

**症状**：
```
CRITICAL: Failed to create file system for "{0}:{1}": config name contains invalid characters
```

**根因**：`--volname "your-phone-model"` 里的空格未加引号，rclone 把 `Mi` 当成了
remote 名。**这条报错里的 `{0}:{1}` 是 rclone 的固定模板，不是真实值**——
别顺着它找问题，要看实际的 argv。

**解法**：手工构造 argv 字符串，只对真正含空格/引号的参数加双引号。
诊断手段：把最终下发的命令行写到临时文件里核对。

### 1.3 `couldn't parse known_hosts_file ... syntax is incorrect`

**根因**：路径含非 ASCII（中文）字符。rclone 对非 ASCII 路径解析有缺陷。

**解法**：运行目录必须纯 ASCII。优先用 `%PHONE_MOUNT_HOME%` 环境变量指定，
否则依次尝试 `<脚本目录>\.pmdata`、`%LOCALAPPDATA%\PhoneMount`、
`C:\ProgramData\PhoneMount`、`C:\PhoneMount`。

**注意**：rclone 命令行里内联 `:sftp,host=...,key_file=C:\...:/path` 也会被
盘符冒号截断（`key_file` 变成 `C`）。**必须用 rclone.conf 配 remote**。

### 1.4 `knownhosts: key mismatch` / `key is unknown`

**根因**：`known_hosts` 文件里主机名格式不对。ssh 客户端写的是 `[host]:port`，
而 rclone 需要裸 `host`；两种都写会重复。

**解法**：不用 `known_hosts_file`，改用 `host_keys` 配置项直接固定主机密钥：

```ini
[ph_xxx]
type = sftp
host = 192.168.1.104
user = u0_aXXX
port = 8022
key_file = C:\PhoneMountData\keys\id_ed25519
host_keys = ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI...
```

获取 host key 的可靠方式：**SSH 登录手机后直接读公钥文件**，不要用 ssh-keyscan：

```bash
cat /data/data/com.termux/files/usr/etc/ssh/ssh_host_ed25519_key.pub
```

`ssh-keyscan` 在 Windows 上与 Termux 的 OpenSSH 10.6 KEX 不兼容，报
`choose_kex: unsupported KEX method sntrup761x25519-sha512@openssh.com` 并静默返回空。

### 1.5 `Can't read and write to file without --vfs-cache-mode >= minimal`

**根因**：Windows 侧应用对文件做随机写，rclone 默认只支持顺序写。

**解法**：加 `--vfs-cache-mode minimal`。

### 1.6 `symlinks not supported without the --links flag`

**解法**：加 `--links`。

### 1.7 挂载成功但读不到文件 / 目录为空

检查 `--log-file`指定的日志。常见原因：
- 手机端未执行 `termux-setup-storage` 授权 → `/storage/emulated/0` 不可访问
- 手机端 sshd 的 `Subsystem sftp` 未配置 → SFTP 子系统不可用

### 1.8 ★ `-HostIP` 不生效：照样扫全网段，还顺手挂了别的设备

**症状**：明明写了 `mount -HostIP 192.168.1.101`，输出却是
「探测 253 个地址」，而且把局域网里**另一台**手机也挂上了。

**根因**：`Get-ScanTargets` 的实现是

```powershell
if ($ExplicitHost) { $targets += $ExplicitHost }   # 只是"额外加一个"
foreach ($ip in (Get-LocalIPv4)) { ... 1..254 ... } # 网段照扫
```

显式 IP 被**并入**网段扫描而非**取代**它。后果有两个：
- 白花 ~13 秒扫 253 个地址
- `Find-Phones` 返回全部设备，`Invoke-Mount` 在没给 `-Device` 时会挂全部

**解法**（已修）：给了 `-HostIP` 就**只返回这一个地址**：

```powershell
if ($ExplicitHost) {
    return @($ExplicitHost | Select-Object -Unique)
}
```

**顺带的两处提速**（22.1 s → 6~7 s）：
- `Get-PhoneIdentity`：3~4 次串行 SSH 合并成 1 次
  （用 `###U###`/`###K###`/`###I###`/`###M###` 分隔符分段取回
  用户名 / host key / phone-id / 型号）
- `Mount-Device` 等待循环：固定 `sleep 2s` → 200ms 起步的渐进等待

---

## 二、PowerShell 相关

### 2.1 脚本解析报错：意外的标记 / 缺少右大括号

**症状**：
```
表达式或语句中包含意外的标记“}”。
语句块或类型定义中缺少右“}”。
```

**根因**：**文件编码**。PowerShell 5.1 读取无 BOM 的文件时按系统 ANSI 代码页
（中文系统 = GBK）解码，UTF-8 中文变成乱码；若乱码字符里出现引号等符号，
解析器直接崩溃。

**解法**：`.ps1` 文件存为 **UTF-8 with BOM**。转换脚本见 `scripts/` 旁的
`fix_encodings.py`（或直接用任意工具加 BOM）。

**判别方法**：如果报错信息里出现乱码中文，就是编码问题，不是语法问题。

### 2.2 `无法加载文件 ... 因为在此系统上禁止运行脚本`

**解法**：用 `powershell -NoProfile -ExecutionPolicy Bypass -File script.ps1`。
不要改系统执行策略。

### 2.3 `已添加项。字典中的关键字:"HTTP_PROXY"所添加的关键字:"http_proxy"`

**根因**：进程环境块里同时存在大小写不同的同名变量（如 `HTTP_PROXY` 与
`http_proxy`）。`Start-Process` 把环境装进大小写不敏感的字典，撞键即抛异常。

**解法**：调用 `Start-Process` 前清理重复键（保留有非空值的那个）。

### 2.4 裸方法调用污染函数返回值

**症状**：函数本该返回字符串，却返回了布尔值/数组，导致调用方报
"不包含名为 Trim 的方法"。

**根因**：PowerShell 中裸方法调用会把返回值写进输出流。
`$proc.WaitForExit(6000)` 返回 bool，会混入函数输出。

**解法**：用 `[void]$proc.WaitForExit(6000)` 显式丢弃。

### 2.5 `$PID` 是只读变量

**症状**：`无法覆盖变量 PID`。

**根因**：`$PID` 是 PowerShell 内置的当前进程 ID，不能赋值，也不能做哈希表键名。

**解法**：换名，如 `$procId`。

### 2.6 `-f` 格式化与续行符组合失效

**症状**：rclone 收到字面量 `{0}:{1}`。

**根因**：字符串拼接跨行 + `-f` 运算符组合时格式串没被正确展开。

**解法**：改用字符串插值 `"${Var}"`，不用 `-f`；要格式化时把 `-f` 单独放在一行。

### 2.7 `Add-Member` 打错层级

**症状**：`devices.json` 里设备跑到 `devices` 对象外面，导致 `rclone.conf` 写空。

**根因**：`Add-Member` 是对**当前对象**加属性。对 `$Registry` 加会挂到顶层。

**解法**：`$Registry.devices | Add-Member -NotePropertyName ... -Force`。

### 2.8 `$MyInvocation.MyCommand.Path` 在函数内为空

**症状**：`无法将参数绑定到参数"Path"，因为该参数是空值`。

**根因**：函数内的 `$MyInvocation` 指向函数自身。

**解法**：在脚本顶层算一次存进 `$Script:ScriptRoot = Split-Path -Parent $PSCommandPath`。

---

## 三、SSHFS-Win / WinFsp 相关

### 3.1 `net use` 报错误 67（找不到网络名）

**根因**：WinFsp.Np 网络提供程序在服务启动时缓存了提供程序映射，
新装的 SSHFS-Win 需重启 `WinFsp.Launcher` 服务才被认领。

**解法**：管理员 PowerShell 执行 `Restart-Service WinFsp.Launcher`；
仍报 67 则重启系统。**注意**：本技能不走 `net use` 通道，直接用 rclone。

### 3.2 `sshfs-win svc` 第二个实例失败：`0x80070050`

**根因**：`svc` 模式注册的 Windows 服务名固定为 `sshfs`，全局唯一。

**解法**：**无解**。这就是本技能改用 rclone 的根本原因。

### 3.3 `svc` 模式写入报 Permission denied

**根因**：Android `sdcardfs` 用 `fsuid=9997(everybody)`，sshfs 按 SFTP 返回的
uid 去 chmod，被拒。

**解法**：加 `-o uid=-1,gid=-1`（用挂载用户身份）。rclone 的 sftp 后端
默认不做这类 chmod，不需额外处理。

### 3.4 挂载盘符在资源管理器不可见

**根因**：管理员权限下映射的网络驱动器，普通用户的资源管理器看不到
（UAC 完整性级别隔离）。

**解法**：挂载必须在**普通用户会话**下执行。

### 3.5 cmd 批处理六个经典坑

若最终仍需交付 .bat 启动器，注意：

1. **裸圆括号**：`if (...)` 块内的 `echo (text)` 会让 cmd 吞掉后续行去找配对括号
   → 崩窗/挂死。提示文本禁用圆括号。
2. **`>` 只能有一个**：`echo x > "file" >nul 2>&1` 第二个重定向覆盖第一个
   → 文件根本没生成。文件重定向必须放最后。
3. **延迟展开吞 `!`**：`EnableDelayedExpansion` 打开时 `!8022` 被当变量名
   → UNC 前缀里的端口被吃掉。用 `setlocal EnableExtensions` 关闭。
4. **`for /f "delims=. "` 是字符集不是分隔符**：正确写法
   `tokens=1,2,3,4 delims=.`（先去前导空格）。
5. **三个八位组必须同一个 for 循环**取，拆开会导致 `%%b`/`%%c` 取到旧值。
6. **`call :sub` 会重置 errorlevel**：子过程结果必须用标记文件传递，
   不能用 `if errorlevel`。

---

## 四、编码与交付

### 4.1 .ps1 → UTF-8 with BOM
### 4.2 .sh → UTF-8 无 BOM + LF
### 4.3 .bat/.cmd → 纯 ASCII

cmd 默认代码页 936，UTF-8 无 BOM 的中文会被按 GBK 读，字节可能恰为 `)` 等
控制字符，破坏括号匹配 → 双击闪退。

### 4.4 沙箱与用户桌面会话隔离

在沙箱里挂载的盘符，`net use` 有记录、进程在跑，但用户的资源管理器读不到
（`DriveNotFound`）。这是会话隔离，不是 bug。

**最终验证必须在用户自己的桌面会话做**：让用户双击启动器，
在「此电脑」确认盘符出现并拖一个文件进去。

---

## 五、手机端（Termux）坑位

### 5.0 ★ sshd 跑在错误的 SELinux 上下文 → 挂载出来是空盘

**症状**：SSH 能连、盘符能挂、写入探针也"成功"，但手机上 `ls /storage/emulated/0`
是 `Permission denied`，资源管理器里盘是空的。

**根因**：SELinux 上下文不对。
`adb shell run-as com.termux` 拉起的 sshd 落在 **`runas_app`** 域，该域没有
sdcard 访问权；而 Termux 应用自身启动的 sshd 落在 **`untrusted_app`** 域，
可以正常读写手机存储。

实测对比：

| 设备 | sshd 的上下文 | `/storage/emulated/0` |
|---|---|---|
| your-phone-model（Termux 内启动） | `u:r:untrusted_app:s0:c133,...` | ✅ 可读 |
| 小米9 lite（adb run-as 启动） | `u:r:runas_app:s0:c249,...` | ❌ Permission denied |

**诊断**：SSH 上去执行 `id -Z`，看 `context=` 那一段。

**解法**：sshd 必须在 Termux 应用进程里启动。手机上直接跑 `setup_phone.sh`
或在 Termux 里跑 `bash ~/.termux/boot/start-sshd` 即可。

**电脑端免交互解法**（手机接着 USB 时）：用 **Termux 自己启动的 tmux server**
新建会话执行脚本 —— tmux server 在 Termux 进程内（untrusted_app），它 fork 出的
会话继承同一上下文：

```bash
SOCK=/data/data/com.termux/files/usr/var/run/tmux-$(id -u)/default
tmux -S "$SOCK" new-session -d -s phonemount_ensure $HOME/.phone_mount_ensure.sh
```

踩过的弯路（都不通，别再试）：
- `am broadcast -a android.intent.action.BOOT_COMPLETED -p com.termux.boot`
  → 受保护广播，shell uid 无权发送
- `am startservice -n com.termux/.app.RunCommandService ...`
  → `Requires permission com.termux.permission.RUN_COMMAND`（签名级）
- 往 `/dev/pts/N` 写命令 → 那是写**输出**不是注入输入
- 在 run-as 上下文里自己起 tmux server → 继承了 runas_app，等于没换

### 5.0b ★ `pgrep -x sshd` / `pkill -x sshd` 在 Termux 上完全无效

**症状**：看门狗日志每 15 秒刷一行 `sshd down (streak=N) - restarting`，
但 sshd 其实活得好好的；`pkill -x sshd` 也杀不掉任何东西。

**根因**：Termux 上 sshd 进程的 comm 名带**完整路径**
（`/data/data/com.termux/files/usr/bin/sshd`），`pgrep -x` 按进程名精确匹配，
自然匹配不上。而用 runsv（termux-services / runit）托管时，argv[0] 又只有
`sshd`（无路径）—— 两种形态都存在，按固定字符串匹配也会漏。

**解法**：逐个读 `/proc/<pid>/cmdline` 判断，并排除干扰项
（`sshd-session` 是会话子进程、`runsv`/`svlogd` 是监管进程、
`start-sshd` 是看门狗自身）：

```bash
sshd_alive() {
  local p cmd
  for p in $(pgrep -f sshd 2>/dev/null); do
    [ "$p" = "$$" ] && continue
    cmd=$(tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null)
    case "$cmd" in
      *sshd-session*|*runsv*|*svlogd*|*start-sshd*|*ensure-sshd*) continue ;;
      *sshd*) return 0 ;;
    esac
  done
  return 1
}
```

**更稳的判据是端口**：`port_up() { (exec 3<>/dev/tcp/127.0.0.1/8022) >/dev/null 2>&1; }`
端口通 = 服务活着。不要用 `ss`/`netstat` 判断 —— 在 `run-as` 上下文里它们
看不到别的进程占用的 socket。

### 5.0c ★ sshd 随会话结束被杀

**症状**：setup 跑完当场能连，几分钟后端口就没了；或 adb 一断开手机就失联。

**根因**：`setup_phone.sh` 第 7 步启动 sshd 时，sshd 是**调用进程的子进程**，
调用方（adb shell / ssh 会话）一结束它就被连带干掉。而第 5 步只是把看门狗
**安装**到 `~/.termux/boot/`，从未让它**常驻运行** —— 于是没人接管。

**解法**：
1. 看门狗用 `setsid` 启动，新会话，父进程退出不受影响：
   `setsid "$WATCHDOG" </dev/null >>"$LOG" 2>&1 &`
2. 部署完立刻把看门狗拉起来，而不是只写文件
3. 判断存活用**端口**，且**端口通就绝不碰**（否则会掐断正在用的 SSH 连接）

### 5.1 `pkill -f sshd` 会杀死保活脚本自身

**症状**：手机 8022 端口全关，sshd 再也起不来。

**根因**：模式 `sshd` 会匹配到脚本自身路径 `.../start-sshd`，脚本自杀。

**解法**：改用 5.0b 的 `sshd_kill()`（排除 `start-sshd`/`ensure-sshd` 自身）。


### 5.2 MIUI 后台限制杀掉 sshd

**症状**：手机刚部署完还能连，锁屏几小时后电脑 scan 就找不到。

**根因**：MIUI/ColorOS 的省电策略会冻结整个 Termux 进程，
watchdog 循环随之停摆，只靠脚本内部的保活是救不回来的。

**解法**（四层，缺一层都会在长时间后掉线）：
1. `~/.termux/boot/start-sshd` —— 15 秒轮询，sshd 一挂立刻拉起
2. `termux-wake-lock` —— 阻止 CPU 进入 idle，避开 idle killer
3. `termux-job-scheduler --period 900000` —— 每 15 分钟由 Android 系统
   唤醒 Termux，即使进程被冻结也能复活 sshd
4. **系统级白名单（必须用户手动做，脚本无法代替）**：
   MIUI 的「应用管理 → Termux → 省电策略 → 无限制」+「自启动」开启 +
   最近任务卡片加锁。详见 `phone-prep.md` 的「MIUI / HyperOS 必做设置」。

**验证**：手机锁屏放置 1 小时后，电脑 `scan` 仍能扫到即生效。

### 5.2b Termux 用户名（uid）因设备而异，不能写死

**症状**：换一台手机挂载，报 `Permission denied (publickey,password,keyboard-interactive)`，
但公钥明明写对了。

**根因**：Termux 的 Android uid 形如 `u0_aXXX`，**每台设备、每次重装都可能不同**。
写死用户名会导致认证失败。

**解法**：先用任意用户名（如 `probe`）连进去（Termux 不校验用户名，只校验公钥），
再执行 `id -un` 拿到真实用户名。脚本的 `Get-TermuxUser` 就是干这个的。

**注意**：这与 5.3 不矛盾 —— Termux sshd **忽略**你填的用户名，
用填的凭据去查 `~/.ssh/authorized_keys`；但 rclone 的 sftp 后端
需要正确的用户名来定位 home 目录，所以必须探测真实值。

### 5.3 Termux 不校验 SSH 用户名

**实测**：`ssh u0_aXXX@<ip>` 与 `u0_aXXX@<ip>` 登录后 `id -un` 都是 `u0_aXXX`。
所以**不能靠用户名区分设备**，必须用 `~/.phone-id` 或 host key 指纹。

### 5.4 MIUI 下 `getprop ro.serialno` 为空

**解法**：设备身份用自己生成的随机 ID + SSH host key 指纹，不要依赖 serialno。

### 5.5 存储权限必须手动授权

`termux-setup-storage` 弹出的系统对话框无法自动化点击，需用户在手机上点「允许」。

### 5.6 sftp 子系统

sshd_config 必须有 `Subsystem sftp internal-sftp`（Termux 的 sshd 支持）。
没有它，SSH 能登录但 SFTP 不可用，rclone 挂载会失败。

### 5.7 端口探测的竞态（会导致"明明在线却扫不到"）

**症状**：同一次扫描，独立运行探到 2 台，子进程里只探到 1 台；
或扫到 N 台但偶尔少一台。手机明明在线却提示"未发现手机"。

**根因**：`ConnectAsync` 是异步的。若实现为
"发起连接 → 固定睡 900ms → 统一看 `Connected`"，
慢响应的目标此时还没完成握手，`Connected` 仍为 false → 被漏掉。

**解法**：等所有连接任务**真正结束**再取结果：

```powershell
$all = $entries | ForEach-Object { $_.Task }
[void][System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]$all, 2500)
foreach ($entry in $entries) {
    if ($entry.Task.IsCompleted -and $entry.Client.Connected) { $open.Add($entry.IP) }
}
```

注意 `WaitAll` 返回 bool，**必须加 `[void]`**，否则 `False` 会混入
函数返回值（见 2.4）。

### 5.8 局域网里存在"未授权设备"

**症状**：scan 报"未发现可用手机"，但局域网里明明有手机开着 SSH。

**根因**：那台设备没写入本机公钥，`Get-PhoneIdentity` 认不出它，
原实现会静默丢弃，用户完全看不到线索。

**解法**：脚本现在用 `Get-SshAuthStatus` 区分三种状态并分别提示：
- `denied` —— 端口通但公钥未授权 → 提示在设备上执行 `setup_phone.sh`
- `unreachable` —— 端口通但 SSH 握手失败 → 提示 sshd 未启动或密钥已变
- 真正可用的设备 → 正常列入表格

### 5.9 国产 ROM 上"另一台设备"被误认

**症状**：局域网里有一台设备开着 8022，看起来像手机。

**判定**：比对 SSH banner 与 host key 指纹。
本项目的 Termux 手机 banner 是 `SSH-2.0-OpenSSH_10.6`；
若看到 `OpenSSH_10.2` 且 host key 指纹与已登记设备完全不同，
那是另一台独立设备（可能是别的路由/开发机），应按未授权设备处理。

### 5.10 ★ `termux-job-scheduler` 在缺 termux-api 时**无限阻塞**

**症状**：执行 setup 或手工跑 `termux-job-scheduler --pending` 时命令**卡住不动**，
既不返回也不报错，SSH 会话挂在那里直到超时。

**根因**：`termux-job-scheduler` 需要通过 `com.termux.api` 的 IPC 通道
把任务注册到 Android JobScheduler。没装 api 时，这个 CLI 会等一个永远不会
到来的 IPC 响应 —— **不是报错退出，是永久阻塞**。

实测：小米9 lite（192.168.1.101）上 `pm list packages | grep termux.api`
返回 0（未安装），`termux-job-scheduler --pending` 直接挂死；
your-phone-model 上装了 api，同一命令正常返回。

**解法**（已固化进 `setup_phone.sh`）：

```bash
# 1) 先判断 api 有没有
if command -v termux-job-scheduler >/dev/null 2>&1 \
   && pm list packages 2>/dev/null | grep -q 'com.termux.api'; then
  # 2) 调用必须加 timeout 兜底
  TS=$(timeout 15 termux-job-scheduler --period 900000 \
        --script "$HOME/.termux/boot/job-scheduler.sh" 2>&1 | tr -dc '0-9')
fi
```

Termux 里有 coreutils，`timeout` 可用（`/data/data/com.termux/files/usr/bin/timeout`）。

**没有 api 也不影响使用**：第 1 层看门狗（`~/.termux/boot/start-sshd`，
15 秒轮询）已经是主力保活手段。job-scheduler 只是第 3 层兜底。

**副作用提醒**：`~/.termux/boot/job-scheduler.sh` 里不要再用
`pgrep -x sshd` 判断存活（见 5.0b），改用端口探测。

### 5.11 USB 数据线是不是必须的？

**不是。** 手机接 WiFi 就能挂载，数据线只在**部署期**需要。

| 通道 | 用途 | 拔线后 |
|---|---|---|
| WiFi / SFTP（rclone → `:8022`） | **全部实际数据流量** | 不受影响 |
| USB / ADB | 部署期：授权公钥、修 sshd_config、纠正 SELinux 上下文 | 失效（已部署好的机器不再需要） |

**自查方法**：
```bash
netstat -ano | grep 8022
```
看到 `192.168.1.105:55548 → 192.168.1.101:8022 ESTABLISHED`，
其中 `.6` 是电脑、`12` 是手机 IP —— 走的是局域网，不是 USB。

**拔线后仍可能失联的三个场景**：
1. 手机重启 → 靠 `Termux:Boot` + `~/.termux/boot/start-sshd`（PPID 必须 =1）
2. 手机 IP 变了 → 跑一次 `PhoneMount.ps1 mount`（盘符不变，靠 `~/.phone-id` 绑定）
3. MIUI 冻结 Termux → 必须手动开「省电策略 → 无限制」+「自启动」（脚本代替不了）

---

## 六、Podroid（安卓上的 Alpine 虚拟机）坑位

### 6.1 ★ 挂载进程没脱离会话 → 盘符"写入被拒绝"的假象

**症状**：挂载后读目录正常，但一写文件就报
「对路径 "X:/xxx.txt" 的访问被拒绝」，而**在虚拟机内部写完全正常**。

**根因**：挂载进程是调用方的子进程。调用方退出 → 进程被连带回收 →
盘符虽然还在（WinFsp 注册项未立刻清除），但所有 I/O 已经无人处理，
WinFsp 把这个状态映射成 `ACCESS_DENIED`。

**辨别方法**：写完立刻到 VM 里 `ls` —— 文件**根本没落地**，
说明请求没送到服务端，而不是服务端拒绝。

**解法**：挂载进程必须用 WMI `Win32_Process.Create` 创建
（父进程是系统服务 `WmiPrvSE.exe`），不能只用 `Start-Process`。
本技能的 `Start-RcloneMount` 已采用此方式。

### 6.2 `rclone mount remote:` 挂到的是 home 目录，不是根目录

**症状**：挂 `podroid:` 后盘里只有 `.ash_history`、`.config` 两个文件。

**根因**：rclone 的 remote 语法里，`remote:` = SSH 登录后的**当前目录**
（root 的 home），`remote:/` = 文件系统**根目录**。

**解法**：挂载路径写 `remote:/`。本技能对 Podroid 用 `$Script:PodroidRemotePath = '/'`。

### 6.3 ★ Podroid 挂上后看不到手机相册

**这不是故障，是设计如此。** Podroid 的 9p 共享**只暴露 Download 一个目录**：

```
mount | grep 9p
→ downloads /mnt/downloads 9p rw,noatime,cache=0x5,access=client,msize=262144,trans=virtio
```

DCIM / Camera / Pictures / Movies 全部不在其中。
要完整访问手机真实存储，仍须用 Termux 走 `/storage/emulated/0`。

### 6.4 Dropbear 不认识 `sftp-server` 的常见路径

**症状**：`sftp` 连接建立后立即断开。

**根因**：Alpine 的 sftp helper 在 `/usr/lib/ssh/sftp-server`，
而 Termux 的 OpenSSH 在 `/usr/libexec/sftp-server`。写死后者会失败。

**解法**：Podroid v1.2.7 起已自带 SFTP helper；
若 VM 镜像早于该版本，在 guest 里 `apk add openssh-sftp-server`。

### 6.5 Dropbear 拒绝加载权限过宽的 authorized_keys

**症状**：公钥写进去了，SSH 仍要密码。

**解法**：`chmod 700 ~/.ssh` + `chmod 600 ~/.ssh/authorized_keys`，
并 `chown root:root`。Dropbear 不像 OpenSSH 那样会宽容处理。

### 6.6 Android 12+ 系统杀后台 VM（exit 137）

**症状**：Podroid 切到后台一会儿，SSH 端口关闭、盘符失效。

**根因**：Android 12+ 的 phantom-process killer 把 QEMU 当"幽灵进程"杀掉。

**解法**（一次性，永久生效）：
```bash
adb shell device_config set_sync_disabled_for_tests persistent
adb shell device_config put activity_manager max_phantom_processes 2147483647
adb shell settings put global settings_enable_monitor_phantom_procs false
```

### 6.7 低端机上 QEMU 慢到不可用 → 用 v1.3.0 的 UML 后端

**现象**：启动 30~60 秒，`npm install` 慢到像卡死。

**根因**：QEMU TCG 软件模拟，CPU 密集任务比原生慢 5~20 倍。
AVF 硬件加速是 Pixel 8+ 独占（需 pKVM）。

**解法**：v1.3.0（2026-11-09 发布）新增 **UML（User-Mode Linux）**后端 ——
guest 内核作为普通 Android 进程直接跑在 CPU 上，无需 root/adb 授权，
任意 arm64 + Android 8+ 可用。实测启动快约 2.5 倍、计算快 2~4 倍。

启用：Settings → Show advanced → Backend → UML (experimental)。
代价：无 USB 透传；Android 12+ 需开「开发者选项 → 禁用子进程限制」。

---

## 七、★ 关掉终端窗口 → 盘符立刻掉线（控制台信号，不是网络问题）

**症状**：挂载成功后任务栏出现一个标题为 `rclone.exe` 路径的终端窗口
（Win11 上由 `WindowsTerminal.exe` 承载）。用户把它当"脚本跑完的残留窗口"
点 X 关掉，**盘符立刻消失**。手机其实一直在线，SSH 也没断。

**根因**：rclone.exe 是控制台子系统程序。用
`Win32_Process.Create` 创建时若不带启动参数，Windows 会为它新建一个
**可见控制台**。关闭该窗口时系统向附着在这个控制台上的所有进程广播
`CTRL_CLOSE_EVENT` → rclone 收到后退出 → WinFsp 挂载随之消失。
这跟「父进程是不是 WmiPrvSE」无关：即使进程已经脱离调用方进程树，
只要它还附着在可见控制台上，就照样被关窗带走。

自查：
```powershell
Get-CimInstance Win32_Process -Filter "Name='rclone.exe'"   # 进程还在？
Get-Process | Where MainWindowTitle -ne ''                   # 有没有 rclone 标题的窗口
```

**解法（2026-11-10 实测）**：给 `Win32_Process.Create` 传
`ProcessStartupInformation`，令 `ShowWindow = 0` (SW_HIDE) 且
`CreateFlags = 8` (DETACHED_PROCESS)。rclone 彻底没有控制台，
既不可见、也不会收到任何窗口的关闭信号。

```powershell
$startup = New-CimInstance -ClassName Win32_ProcessStartup -ClientOnly `
    -Property @{ ShowWindow = [uint16]0; CreateFlags = [uint32]8 }
Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
    CommandLine               = $fullCmd
    ProcessStartupInformation = $startup
}
```

**三个实测结论（别踩）**：

| 组合 | 结果 |
|---|---|
| `ShowWindow=0` + `CreateFlags=8` (DETACHED_PROCESS) | ✅ ReturnValue=0，`MainWindowHandle=0`，无窗口 |
| 仅 `ShowWindow=0` (SW_HIDE) | ✅ ReturnValue=0，窗口隐藏（但仍有控制台，作二级兜底） |
| `CreateFlags=0x08000000` (CREATE_NO_WINDOW) | ❌ **ReturnValue=21「无效参数」**，WMI 不接受 |
| `CreateFlags=524288` | ❌ ReturnValue=21 |

`Start-RcloneMount` 已实现三级降级：
`SW_HIDE+DETACHED` → `仅 SW_HIDE` → `无 startup 参数（会弹窗，输出警告）` →
WMI 整体不可用时退回 `Start-Process -WindowStyle Hidden` + `CreateNoWindow`。

**双击入口分工（2026-11-10 晚用户定稿）**：
- **日常挂选** → `mount_silent.vbs`：零窗口，双击即走。
  `WScript.Shell.Run(..., 0, False)` 隐藏 PowerShell 宿主，主脚本再用
  `SW_HIDE + DETACHED_PROCESS` 拉起 rclone；启动记录写
  `%TEMP%\phonemount_last.log`，明细写 `桌面\手机挂载\挂载结果.txt`。
- **调试 / 看结果** → `mount_phone.cmd` 与桌面 `mount_phone_new.cmd`，
  末尾**保留 `pause`**，跑完窗口停留，可逐台核对结果与「成功挂载 N 台」汇总。
  早期曾为避免任务栏窗口删掉 pause，那是误判：**杀掉 rclone 的是
  rclone 自己附着的可见控制台（CTRL_CLOSE_EVENT），不是 .cmd 那个窗口**。
  rclone 脱离后，关掉调试窗口不会掉盘。技能版仅在无参数双击时暂停，
  带参数（`status` / `unmount` / `-HostIP`）的脚本化调用不暂停，否则自动化会挂死。

VBS 里**不要**写 `cmd.exe /c "powershell ... -File "a.ps1" > "x.log" 2>&1"`：
`cmd /c` 只在恰好两个引号时剥离外层引号，四个引号会解析错乱。
现版本直接跑 powershell.exe，日志由 VBS 自己用 FileSystemObject 写。

**验证记录（2026-11-10）**：卸载全部 → 用新代码重挂 Y:(小米 9 lite)
与 Z:(Podroid) → 两个 rclone 进程 `MainWindowHandle` 均为 0 →
任务栏无新增窗口 → 调用挂载的 PowerShell 进程退出后盘符仍在 →
Y:/Z: 中文文件写读删均通过 → 双击静默启动器后日志生成、无窗口、盘符仍在。

---

## 八、双击挂全部 + 右键断开：完全由用户掌控（2026-11-10 晚）

需求：三部手机同时开机；用户双击一个入口就能把**所有能连上的**挂上；
在盘符右键点「断开」就能干净断开；挂/断都不依赖终端或助手。

### 8.1 Windows 自带的「断开连接」是假的

`--network-mode` 下 `WNetGetConnection('Y:')` 返回
`\\server\your-phone-model`（rc=0），`net use` 里也有记录，资源管理器因此显示
「断开连接(&D)」。但真正执行断开的 API 是失败的：

```python
ctypes.WinDLL('mpr').WNetCancelConnection2W('Y:', 0, True)   # -> 2250
```

`2250 = ERROR_NOT_CONNECTED`。原因：WinFsp.Np 只实现 `NPGetConnection`，
**不实现 `NPCancelConnection`**；`net use Y: /delete /y` 同样报
「找不到网络连接」。这是 WinFsp 伪网络盘的固有行为，rclone 文档里
`--network-mode` 也只承诺「挂载成网络驱动器」，没承诺可断开。

- 试过在 `HKCU\...\Drive\shell\Disconnect` 加 `ProgrammaticAccessOnly`
  隐藏系统动词 → **无效**（该动词由 shell 动态生成，注册表里没有对应项），
  已撤销，不要重试。
- 结论：另注册一个自定义菜单项，并明确告诉用户「别点系统那个」。

### 8.2 固定盘 vs 网络盘：删除能力的对照实验

曾试图去掉 `--network-mode` 来消除那个无效菜单项，结果引入更严重的退化。
同一台手机、同一套参数，只切换形态（各挂载一次、用随机文件名测）：

| 形态 | 列目录 | 写 | 读 | 立刻删 | 等 6 秒再删 |
|---|---|---|---|---|---|
| 固定盘（无 `--network-mode`） | OK | OK | OK | ❌ ACCESS_DENIED | ❌ ACCESS_DENIED |
| **网络盘（`--network-mode`）** | OK | OK | OK | ✅ | ✅ |

`ACCESS_DENIED` 是 **WinFsp 在本地就拒绝了**，rclone 日志里根本没有删除请求
（DEBUG 级只能看到 `newRWFileHandle / Flush / Release`）。
所以 `--network-mode` 必须保留，代价只是多一个无效菜单项。

顺带两个**不能改**的参数（都实测过，会让连写都被拒）：
`--file-perms 0777 --dir-perms 0777`、`--vfs-cache-mode writes`。
本机 rclone 1.75.2 + WinFsp 只有「默认权限 + `minimal`」可用。

### 8.3 ★ 探针固定文件名导致「整批假失败」

这是本轮最隐蔽的坑，一度被误判成上面几种参数变体的问题。

`Test-DriveWritable` 原本每次用随机名 `_pm_probe_<8位>.txt`。
为避免残留文件改成固定名 `.phonemount_probe` 后：
`--vfs-cache-mode minimal` 会在缓存里累积**同名对象**（日志里
`vfs cache: cleaned: objects 60 (was 60)`），之后对同名文件的写入被
WinFsp 拒绝 → 每次挂载都判失败 → 三台全挂不上，且日志里看不到任何 ERROR，
只有 `The service rclone has been started.`（容易误以为 rclone 启动失败）。

对照：手工用**新文件名**挂载同一设备，列目录 130 项、写读全部正常。

**规则**：
1. 探针名必须每次随机；
2. 先 `[IO.Directory]::GetFileSystemEntries()` 列目录（零副作用，
   能区分「卷正常」与「手机存储权限被拒」）；
3. 删除探针**只尽力而为**，失败绝不能判挂载失败；
4. status 也用同一判据，不能只看 rclone 进程或 `Test-Path`。

### 8.4 其它同步修掉的问题

| 现象 | 原因 / 解法 |
|---|---|
| 刚开机双击少挂一台 | Termux:Boot / `runsv` 拉起 8022 有几十秒延迟。`mount` 在「发现数 < 已登记数」时等 10 秒重扫一轮并合并 |
| 双击时已连的盘闪断 | 旧实现无条件先杀再挂。改为「进程在 + 可写 → 保持」，只补挂缺的；`-Force` / `-Drive` 可强制重挂 |
| 某台失败后留下「看得到打不开」的僵尸盘 | 失败分支补 `Stop-RcloneForDevice -Silent`，并等盘符真正消失 |
| 一台坏设备拖住整批 ~90 秒 | 等待循环 48→20 次（约 17 秒）；日志出现 `permission denied` 等不可自愈错误时提前判失败；每台 `try/catch` 包住，异常不中断循环 |
| status 误报「已挂载」 | 改为 `Test-DriveWritable`（列目录 + 随机写读） |
| 结果看不到 / 不知道哪台没挂 | 每次写 `桌面\手机挂载\挂载结果.txt`：各盘状态、失败原因、已登记但未上线的设备及处理提示 |
| `install_shell_menu.ps1` 解析报「意外的属性」 | `.ps1` 无 UTF-8 BOM，PowerShell 5.1 按 GBK 读，中文乱码吞掉引号。用 Python `encoding='utf-8-sig'` 补 BOM；`.vbs`/`.cmd` 保持纯 ASCII |

### 8.5 your-phone-model：存储权限被撤（不是 SELinux 上下文）

症状：SSH 能连、`id -Z` 是 `untrusted_app`（正确），但
`ls /storage/emulated/0` 报 `Permission denied`，rclone 报
`Dir.Stat error: error listing "": permission denied`。

查 `/proc/<pid>/status` 的 `Groups`，所有 Termux 进程都是
`3003 9997 20133 50133` —— **缺 `1015 (sdcard_rw)`**。
`/storage/emulated/0` 属 `root:sdcard_rw 0771`，没这个组就进不去。
Android 9 (API 28) 上这是运行时存储权限被系统回收（MIUI 常见），
与开机早期自启继承进程组无关，也**不是** SELinux 上下文问题。

- `pm grant com.termux android.permission.READ_EXTERNAL_STORAGE` 在 app
  进程里执行会被拒：`Neither user 10133 nor current process has
  android.permission.GRANT_RUNTIME_PERMISSIONS`（需 adb shell）。
- **可行解法**：SSH 里执行 `echo y | termux-setup-storage`，它会发
  `com.termux.app.reload_style` 广播，手机上弹出存储授权框，点「允许」后
  存储立刻可读（实测 `/storage/emulated/0` 随即能列出 DCIM/Download）。
- 若仍不行，需用户打开一次 Termux App 确认权限，或插 USB 后用
  `adb shell pm grant ...`（shell uid 才有授权权限）。

### 8.6 最终形态与验证

- 双击 `桌面\手机挂载\后台挂载_无窗口.vbs` → 扫描全网段 + 挂所有在线设备
- 右键 `断开手机挂载(&D)` → `unmount_silent.vbs` → `unmount -Drive <盘符>`
- 菜单注册：`install_shell_menu.ps1`（`HKCU\Software\Classes\Drive\shell\PhoneMountDisconnect`，
  命令 `wscript.exe "<vbs>" "%1"`；`%1` 的尾部反斜杠必须在 VBS 里去掉，
  否则 `"Y:\"` 会被 `CommandLineToArgvW` 当成转义引号解析错乱）
- 菜单项会出现在**所有**盘符（含 C:）；脚本按 `devices.json` 反查，
  非手机盘静默忽略，无副作用。

验证链路（全部实测通过）：
`net use` 残留清理 → 卸载全部 → 静默双击挂 X:/Y:/Z: → DriveType=4 →
三台中文写/读/删全部 OK → 任务栏零窗口 → 模拟右键菜单点击断开 Y: →
Y: 消失、X:/Z: 不受影响 → 再双击静默入口 → 三台全部挂回 →
结果文件列出 3 台成功 + 未上线提示。

## 九、Tailscale 远程访问坑位（2026-11-12）

### 9.1 ★ 授权链接轮换 / 授权落到旧 node key（点多少次都连不上）

**症状 A（链接轮换）**：`docker ps` 显示 `Up N seconds`（N 总是很小）；
`RestartCount` 持续增长；日志刷出十几条不同的 authURL；`tailscale status`
恒为 `Logged out.`；状态卷 `tailscaled.state` 只有 ~119 B（空态，不是卷坏了）。

**症状 B（授权落空，更隐蔽）**：用户用 Microsoft 登录**成功**，管理页确实出现
`fn-nas-phonemount` 节点，但容器仍 `BackendState: NeedsLogin`；本机
`tailscale status --json` 里该 peer `Addrs=null` / `RxBytes=0` /
`InMagicSock=false` / `AllowedIPs` 只有 /32。日志里 `node=[XXXX]` 在两次启动
之间**变过**（实测 07:57 `[RiVkz]` → 08:27 `[XapIE]`）。
→ **authURL 绑定的是生成它的那把 node key**；容器一重启换 key，授权就落在旧
key 上，管理页留下一个从未真正连上过的空壳节点。

**原因**：两个官方默认值叠加——

1. `TS_AUTH_ONCE` 默认 **false**：每次容器启动强制重新登录，把已授权节点踢回
   `Logged out`。
2. `TS_BOOT_TIMEOUT` 默认 **60s**：未授权即
   `failed to auth tailscale: context deadline exceeded` 退出，
   `--restart unless-stopped` 拉起 → 换 authURL（也可能换 node key）→ 旧链接作废。
   实测 14 次重启刷出 16 条链接。

⚠️ **改成 30m 依然不够**：用户常隔几十分钟才点链接，容器照样会在点之前超时
重启。实测 08:27 重启、08:53 用户授权 → 触发症状 B。

**解法**：`start_tailscale_subnet.sh` 固定三项（2026-11-12 二次修复后）：

```bash
-e TS_AUTH_ONCE=true
-e TS_BOOT_TIMEOUT=168h     # 7 天；PHONEMOUNT_BOOT_TIMEOUT 可覆盖，别用 30m
-e TS_USERSPACE=1           # 官方默认；飞牛 OVS 上内核 TUN 转发全线不通，见 9.3
```

授权成功后 `tailscale up` 立即返回，不会真等 7 天；此后状态卷写入登录态，
重启才不会换 key。
**判据**：`RestartCount=0` + authURL 长期不变 + 授权后 `BackendState: Running`。

⚠️ **更正一个早期误判**：未登录时 `tailscaled.state` 不会更新，重建/重启容器
**会生成新 node key**，所以「状态卷保留 → 重建后应直接连上」是错的，必须重新
授权一次。管理页可能出现两个同名节点，删掉离线空壳，给新在线的批准路由。

仍失败就**不要再点链接**，改走 auth key：管理页
`Settings → Keys → Generate auth key` →
`bash start_tailscale_subnet.sh tskey-auth-...`，同步注册自动认证，
不依赖链接轮换与控制平面长连接通知。

### 9.2 授权成功但外地仍连不上：还有三件事

按顺序核对，缺一不可：

1. 管理页 `admin/machines` → `fn-nas-phonemount` → **Edit route settings**
   → 批准 `192.168.1.0/24`（不批准，宣告了也不生效）。
2. Surface 装 Windows 客户端并登录**同一账号**：本机判据是存在
   `C:\Program Files\Tailscale\tailscale.exe`、服务 `Tailscale`、
   名为 Tailscale 的虚拟网卡；三者都没有就是没装。
3. 授权链接、管理页、Surface 客户端必须是**同一个 Tailscale 账号**；
   用不同身份提供商（Microsoft / Google / GitHub）会落进不同 tailnet。

**账号/路由都对了仍不通**：`docker logs` 看是否 DERP 中继；飞牛上跑
`bash ~/phonemount/verify_tailscale.sh` 看三台手机端口是否 OPEN。
⚠️ **不要用 `ping 192.168.1.100` 判断隧道是否通** —— 人在家时 ping 通很可能
只是本地 Wi-Fi 直连。硬判据见 9.3。

### 9.3 ★ 授权和路由都对，但 192.168.1.x 全部超时：内核 TUN 在飞牛 OVS 上转发不了

**症状**：`BackendState: Running`、本机 peer `AllowedIPs` 含 `192.168.1.0/24`、
`tailscale ping` 成功、`100.64.0.3:51234` 能 SSH，但
`192.168.1.100/.4/.12/.19` 的 51234 / 8022 / 9922 **全部超时**。
Windows 路由表里 Tailscale 那条 `192.168.1.0/24` metric 5 压过本地 286。

**诊断链（2026-11-12 实测计数）**：

1. `iptables -L ts-forward -n -v` 计数 137 → **153**：包进了隧道、FORWARD
   接受并打了 mark，说明 WG 侧没问题。
2. `iptables -t nat -L ts-postrouting -n -v` 的 MASQUERADE **恒为 0**：
   包以 `100.64.0.2` 这个 Tailscale 源地址发给手机，手机回包找不到路 → 超时。
3. 手工补 `iptables -t nat -A POSTROUTING -s 100.64.0.0/10
   -d 192.168.1.0/24 -j MASQUERADE` **仍不命中**（规则计数 0）。
4. `ip route get 192.168.1.107 from 100.64.0.2` → `Network is unreachable`。
5. 根子上的限制：`net.ipv4.conf.all.src_valid_mark=0`，而容器内
   `/proc/sys` **只读**，tailscaled 改不了；飞牛是 OVS + nftables 混合环境。

**根因**：`TS_USERSPACE=0`（内核 TUN）做 subnet router 依赖「策略路由 +
src_valid_mark + ts-postrouting SNAT」三件套，飞牛这套宿主机给不了。

**解法**：改回官方默认 `TS_USERSPACE=1`（userspace-networking），让
tailscaled 用自己的 netstack **代拨**局域网 TCP，整条内核转发链直接绕过去。
`start_tailscale_subnet.sh` 已默认 1；`PHONEMOUNT_USERSPACE=0` 只留给别的
宿主机。重建后 `ip -brief addr` 里**没有 tailscale0 接口是正常的**，别据此判失败。

**验证判据（决定性，别用 ping）**：在飞牛上
`ss -tan | grep -E ':8022|:9922'`。若看到

```
192.168.1.100:35558 -> 192.168.1.107:8022    ESTAB
192.168.1.100:43188 -> 192.168.1.101:8022  ESTAB
192.168.1.100:34894 -> 192.168.1.110:9922  ESTAB
```

源地址是 **NAS 自己（192.168.1.100）** 而不是 Surface 的 `192.168.1.109`，
才证明流量真的进了 WireGuard 隧道、由 netstack 代拨成功。
2026-11-12 09:25 实测三台均 ESTAB，X:/Y:/Z: 中文写读正常。
日志里偶见 `netstack: ... packet was not handled`、
`Health: hasn't received a network map` 可忽略，以本机视角 peer 的
`Online=true` / `InEngine=true` / `LastHandshake` 是否刚更新为准。

### 9.4 在家 vs 外地：`--accept-routes` 必须切换

Windows 客户端这个开关是**持久化**的，两个场景要求相反：

| 场景 | 开着会怎样 | 关掉会怎样 |
|---|---|---|
| 在家 | 本地 `192.168.1.0/24` 也绕道 NAS 容器（metric 5 压过本地 286）；**容器一挂，家里连 NAS 和手机全断**（内核 TUN 阶段实测过） | 本地 Wi-Fi 直连，最稳 |
| 外地 | 流量进隧道，能挂载 | 流量走酒店本地网段，**永远连不上家里手机** |

已固化进技能：`PhoneMount.ps1` 的 `Set-TailscaleRoutes` 在 `Invoke-Mount`
最开头执行，默认（在家）设 `--accept-routes=false`，传 `-RemoteMode`
（外地）设 `true`；找不到 `tailscale.exe` 或命令失败一律静默跳过，
绝不影响原有 rclone 挂载。桌面 `后台挂载_无窗口.vbs` 走在家模式，
`远程直连_无窗口.vbs`（技能真源 `scripts/remote_direct.vbs`）带
`-RemoteMode` 走外地模式。状态会写进 `挂载结果.txt` 的「网络模式」行。

### 9.5 ★ 光猫没有静态 DHCP / 地址保留，IP 漂移了怎么办

**背景**：中国移动 H2-2 管理页没有「静态地址分配 / 地址保留 / IP-MAC 绑定」
（用户 2026-11-12 09:37 确认）；本机 DHCP 服务器 `192.168.1.1`、租期 24 h，
Podroid 已从 `.7` 漂到 `.19` 一次。**但这不影响外地使用** —— 不再依赖固定 IP。

**两个必须先纠正的旧判断**：

1. 「外地扫 /24 太慢、会超时」是错的：`Test-TcpPort` 用 `ConnectAsync`
   一次性发起 254 个连接 + `WaitAll(2500ms)`，不是「254 个地址排队等超时」。
   实测经 WireGuard 隧道扫家庭 /24 = **11.7 s**（本地 13 s）。
2. 「外地怀疑 IP 漂移就用后台挂载兜底」更错：`Get-ScanTargets` 默认扫
   `Get-LocalIPv4` 所在网段，人在外地那是**酒店网段**，扫不到家里的手机。

**解法（已固化进 `PhoneMount.ps1` / `remote_direct.vbs`）**：

- `Get-ScanTargets` 新增 `-HomeSubnet -Registry`：从 `devices.json` 登记的
  host 取前三段（如 `192.168.1`）生成 254 个目标，扫的是**家里**网段。
- `Find-Phones` / `Invoke-Scan` 传递这两个参数；`Invoke-Mount` 在
  `-RemoteMode` 下：① 未传 `-HostIP` 时从 `devices.json` 读登记 IP 组快速目标
  （VBS **不再硬编码** ipList）；② 发现数 < 登记数 → `Find-Phones -HomeSubnet`
  扫家里网段并合并；③ 把新 IP 同步回 `devices.json` + `rclone.conf`。
  ③ 必须单独做：幂等挂载会「保持」已有盘而不重写注册表，否则下次仍按旧 IP 探。
- 开机延迟补偿加 `if (-not $RemoteMode ...)`：远程模式不能触发本地网段重扫。

**实测（09:37）**：正常远程 10.6 s 挂 3 台；把 `fp-f050...` 的 host 故意改成
`192.168.1.111` → `按登记 IP 只找到 2/3 台，自动扫描家里网段` →
`IP 已变化：your-phone-model  192.168.1.111 -> 192.168.1.107（更新登记表）` →
3 台挂上，总 16.2 s。测试后已恢复备份、回到在家模式，X:/Y:/Z: 全程未断。

**可选加固（可以不做）**：Android 在该 Wi-Fi「高级 → IP 设置 → 静态」手动填
`.4/.12/.19`、网关与 DNS `192.168.1.1`、掩码 /24；Podroid 改宿主手机的同一处
Wi-Fi 设置即可。代价是 DHCP 不知道这三个地址被静态占用，理论上有 IP 冲突风险；
**不做也完全能用**。

**排查**：`%TEMP%\phonemount_last.log` + 桌面 `挂载结果.txt`；外地双击了
「后台挂载」扫不到属正常，改用「远程直连」。

### 9.6 ★ 换网络真验证：三个会伪造「成功」的判据（2026-11-12 10:0x）

**背景**：09:25 的「全部打通」是在家 LAN 上把 `192.168.1.0/24` 路由强制指向
Tailscale 接口**模拟**的，不是真跨网。10:00 切到移动 WiFi `MIFI-001826`
（`192.168.100.0/24`）才做第一次真验证：隧道先经 `DERP(tok)` 通了一阵
（tracert 第一跳 140~179 ms、经 `100.64.0.3` SSH 成功），随后数据面掉线：
`tailscale ping no reply`、`100.x` ICMP/TCP 全超时、SSH 到手机
`Connection timed out`；但服务 `Running`、TUN `Up`、`BackendState=Running`、
`Health=[]`。**状态显示在线 ≠ 隧道可用。**

**坑 1 · VFS 缓存伪造「可写」**
`--vfs-cache-mode minimal` 写入先 `vfs cache: queuing for upload in 5s`；
5 秒内读回、删除都在本地缓存完成，文件**从未上传**。日志证据：
`xxx.txt: vfs cache: removed cache file as file deleted`，
写文件等 8 s 后 `in use 1, uploading 1` 一直不结束，
且 `netstat -ano | findstr :8022` 里三个 rclone PID **零个** socket。
→ 「中文写读删通过 + 列目录有条目」**不能**作为链路判据。

**坑 2 · `TcpClient.BeginConnect` + `WaitOne` 是假阳性**
连接失败时 wait handle 同样被 signal，`WaitOne` 返回 true。之前几轮
「四个 192.168.1.x 端口全 True」全是错的。正确写法：

```powershell
$t = $c.ConnectAsync($ip, $port)
if ($t.Wait(8000) -and $c.Connected) { 'CONNECTED' } else { 'FAIL/TIMEOUT' }
```

或直接 SSH / `Test-NetConnection`。

**坑 3 · 换网络后旧 rclone 会话必死，幂等判断却「保持」**
本机 IP 从 `192.168.1.109` 变成 `192.168.100.103` → 旧 SFTP 长连接源地址失效；
「进程在 + 可写（缓存）」让 `Mount-Device` 判成「已连接，保持」，
结果文件显示 3 台成功、实际全是僵尸盘。**已修（2026-11-12）**：
`Invoke-Mount` 记录 `C:\ProgramData\PhoneMount\last_local_ip.txt`，
IP 变化即 `$Script:ForceRemount=$true`，`Mount-Device` 跳过幂等保持；
只在 `$okCount > 0` 时回写基准。`Write-MountResult` 在外地模式的
「挂回」提示改为「远程直连_无窗口.vbs」（原来误导用户点「后台挂载」，
那会扫错网段并关掉子网路由）。

**真验证硬判据**（按顺序，缺一不算通）：
1. `Get-NetRoute -DestinationPrefix '192.168.1.0/24'` 下一跳是 Tailscale 接口；
2. `tailscale ping fn-nas-phonemount` 有 pong，记录是 direct 还是 DERP；
3. SSH 到 `100.64.0.3:51234` 成功（证明 WireGuard 数据面活着）；
4. **写文件 → 等 > 5 s → 从手机侧 `ls` 确认落盘**，或日志出现上传完成且
   无 `couldn't connect SSH`；
5. 本机能看到 rclone PID 的 ESTABLISHED 会话。

**已解决（10:21，见 9.7）**：换到带 IPv6 的手机蜂窝热点后，五条硬判据全过。
问题不在方案，而在 `MIFI-001826` 这个网络的 NAT/防火墙维持不住 DERP 长连接。

### 9.7 ★ 真跨网验证通过：IPv6 直连是成败分水岭（2026-11-12 10:21）

**环境**：Surface 连 `iPhone 17` 蜂窝热点，`172.20.10.8` / 网关
`172.20.10.1`（不撞家里 `192.168.1.0/24`）；家里仍是移动宽带 + 飞牛 NAS。

**五条硬判据全过**：

1. `Get-NetRoute -DestinationPrefix '192.168.1.0/24'` → 下一跳
   `100.100.100.100`，Tailscale 接口 IF=34；
2. `tailscale ping -c 3 fn-nas-phonemount` →
   `pong ... via [2409:8a1e:3b42:…]:51734 in 21ms`（**IPv6 P2P direct**）；
3. `ssh -p 51234 mac@100.64.0.3` 成功；
4. 三盘写探针、等 12 s，SSH 到 `192.168.1.x:8022/9922` 直接 `cat` 读回
   `HOTSPOT_OK_X/Y/Z_10:21:30`；rclone 日志 `Copied (new)` +
   `upload succeeded try #1`（10:21:36/37）。删除后手机侧 `REMOVED_ON_PHONE`；
5. `Get-NetTCPConnection` 三条
   `100.64.0.2:* → 192.168.1.107:8022 / .12:8022 / .19:9922` Established。

X:/Y:/Z: 三盘保持，3 个 rclone 进程。

**为什么 10:0x 失败、10:21 成功**：`MIFI-001826` 只有 IPv4，Tailscale 打洞
失败只能走 `DERP(tok)`，中继长连接被该网络 NAT 清掉后数据面断，而服务状态
仍显示在线；蜂窝热点带 IPv6 全局地址，magicsock 直接 IPv6 打洞成 P2P，
RTT 21 ms 且会话稳定。**判断网络好坏看 `tailscale status` 那行的
`active; direct` 还是 `active; relay`，不看托盘、不看 `BackendState`。**
注意 `--json` 里的 `"Relay": "tok"` 只是「首选中继区域」，
容易被误读成「正在走中继」。

**换网自愈代码实测生效**：`last_local_ip.txt` 基准
`192.168.1.109 → 172.20.10.8` 触发 `$Script:ForceRemount`，
三个 rclone 在 10:19:13/15/17 重建，结果文件 10:19:20 显示
「扫描到 3 台，成功 3 台 / 外地模式」，挂回提示也已正确指向远程入口。
9.6 修的三处（VFS 缓存假象、BeginConnect 假阳性、换网僵尸盘）
在真实网络切换中都被验证有效。

**空闲时 socket 归零不是掉线（10:25 复验）**：10:23 查
`Get-NetTCPConnection` 曾显示到手机的 ESTABLISHED 为 0，但 `tailscale ping`
仍有 pong；随即写探针，立刻出现
`100.64.0.2:53041 → 192.168.1.107:8022 Established`，等 9 s 手机侧
`cat` 读回内容、日志 `upload succeeded`。rclone 的 SFTP 长连接空闲被回收后
按需重建，**不要用「socket 数 = 0」单独判断链路已死**；9.6 那次零 socket
之所以是坏消息，是因为同时伴随 `tailscale ping no reply` + 上传卡住。

**外地连不上的排查顺序**：先看 `tailscale ping` 有无 pong →
有 pong 再查上面五条 → 若只有 `relay` 且很快 `no reply`，
换一个有 IPv6 的网络（手机蜂窝热点通常可以）或重启 Tailscale 服务，
不要反复双击挂载入口。

## 9.8 一键自动模式：在家 / 外地自动切换（2026-11-12 10:5x）

**需求**：用户不想自己判断在家还是外地、也不想自己开 Tailscale，只双击一次。

**实现**：`PhoneMount.ps1` 新增 `-AutoMode`（`Resolve-AutoNetworkMode`）；
桌面 `后台挂载_无窗口.vbs` / `远程直连_无窗口.vbs` / `mount_phone_new.cmd`
全部改成 `mount -AutoMode`。两个 VBS 现在注释不同但行为完全一致，
`-RemoteMode` 保留作手工强制外地的逃生口。

**判定顺序（顺序不能换）**：

1. 读 `devices.json` 的登记 `(IP, 端口)`，推断家里网段。
2. **先关 `--accept-routes` 并等路由撤销**：不这么做，人在外地但路由残留时，
   探活会经隧道回到家里手机，被误判成「在家」→ 关掉路由 → 立刻挂不上。
3. 纯本地 TCP 探活（`Test-TcpPort` 的 `ConnectAsync` 判据，见 9.6）。
4. `Get-AutoModeDecision`：`≥2 台 → 在家`；
   `1 台 + 本机 IP 与网关都在家网段 → 在家`；`1 台但不在家网段 → 外地`；
   `0 台 → 外地`。本机网段只作弱辅助，因为外地热点常复用
   `192.168.1.0/24`；用 SSID 白名单更糟，换路由器就失效。
5. 在家 → 路由关、本地直连；外地 → `Ensure-TailscaleReady` 拉起服务/连接、
   开路由、等路由出现、再经隧道回探手机端口（不看托盘、不看 ping）。
6. 模式写入 `last_network_mode.txt`；模式变化或重新拉起过 Tailscale 就
   `$Script:ForceRemount=$true`，避免旧 SFTP 会话变成僵尸盘。

**四个新踩坑（都已在代码里规避）**：

- `tailscale status --json` / `debug prefs` **不能 `ConvertFrom-Json`**：
  `Out-String` 会按控制台宽度折行，且 JSON 里有中文显示名等非 UTF-8 字节，
  PowerShell 5.1 直接报「传入的对象无效」。改成
  `(& $exe debug prefs) -join "`n"` 再用正则取
  `RouteAll` / `WantRunning` / `LoggedOut` 三个布尔值。
- `tailscale up` **带参数**会把未指定的设置重置；**不带任何参数**才是
  「把 `WantRunning` 置回 true、其它不动」（官方 help 原文），用来恢复
  用户点过 Disconnect 的状态。用 `ProcessStartInfo + WaitForExit(12000)` 包一层，
  避免已登出时卡在交互式认证。
- `tailscale set --accept-routes` 返回 0 **不代表路由已装好**：必须轮询
  `Get-NetRoute`（Tailscale ifIndex 或 NextHop `100.100.100.100`，
  且 `DestinationPrefix` 匹配家里网段）等收敛，最多 6 s；
  同时兼容 /24 与三条 /32 宣告。
- **登录态脚本无法代替**：`LoggedOut=true` 时必须用户在托盘 / 浏览器完成
  Microsoft 认证。此时脚本拉起 `tailscale-ipn.exe` 界面（唯一会出窗口的分支）
  并在结果文件写明原因；不要向用户承诺「全自动连上」。

**别把「在家不需要 Tailscale」理解成停服务**：在家模式只是
`--accept-routes=false`，流量不绕隧道；**不停服务、不卸载**。
服务是 `Automatic`，留着无害，出门时才能被自动拉起。
若用户点的是托盘 `Log out`，仍需手动重新登录一次；节点密钥默认
180 天过期，长期在外建议在 admin console 关掉 key expiry。

**结果文件新增两行**：`网络模式: 在家/外地模式（自动）…` 与
`自动判定: 已先关闭子网路由…；本地直连探到 3/3 台…；本机在家网段=…`。
排查先看这两行，再区分是网络问题还是 Tailscale 问题。

## 9.9 新增第四台设备（新 Podroid）暴露的两个脚本 bug（2026-11-22）

**背景**：接入一台全新 Podroid（`.11:9922`，Alpine 3.24.2，指纹
`SHA256:REDACTED_HOSTKEY`，ID
`pd-9af884ba19eb7472`），用户口误说端口 `99922`（超 TCP 上限 65535，
实际 9922）。旧 Z 盘那台 `.19` 已关机，两机指纹不同不会串台。

**新机首次接入流程**（技能无法全自动，安全边界决定）：
1. `root/podroid` 密码登录（此时公钥未授权，`scan` 只会报 `denied`）；
2. 用固化脚本投递公钥：`ssh -p 9922 root@<IP> 'bash -s' -- --pubkey "<pubkey>" < setup_podroid.sh`；
3. **先验证公钥免密登录成功，再禁密码**——顺序反了会把自己锁在外面；
4. 禁密码：改 `/etc/conf.d/dropbear` 的 `DROPBEAR_OPTS="-s"`。
   ★ `rc-service dropbear restart` 的 stop 用 `start-stop-daemon --stop`，
   老 master 未必立刻退，新进程因端口占用起不来。必须干净重启：
   `nohup sh -c 'rc-service dropbear stop; sleep 2; rc-service dropbear start' &`，
   等几秒后用公钥重连确认 master 命令行带 `-s`、密码登录报
   `BadAuthenticationType (allowed: publickey)` 才算禁成功。

**Bug ① `$phones += $p` 崩 `op_Addition`**（第 1982 / 2023 行）：
`Find-Phones` 的 `return $found` 在**只找到 1 台**时返回标量 PSObject
（PowerShell 函数自动展开单元素数组），`+=` 对标量报「PSObject 不包含
op_Addition」。以前 3 台全在线是数组所以没暴露；新增第四台后
「4 台登记 / 只 2~3 台在线」首次触发，挂载整个崩掉（`EXIT=1`）。
修复：两处合并 `$again` 前加 `$phones = @($phones)` 强制数组化。
**教训**：合并扫描结果前一律 `@()` 包裹，别假设函数返回数组。

**Bug ② 全段扫描漏掉慢响应的 Podroid**：在家 `Find-Phones` 扫本机 /24
共 506 个地址，`Test-TcpPort` 原超时 2500 ms；并发量大 + Podroid 的
dropbear（Alpine VM）首包慢，在线的 `.11` 被漏判成离线
（日志「2 个 Termux 开放, 0 个 Podroid」，但显式 `-HostIP 192.168.1.102`
扫秒出）。修复：`Test-TcpPort` 默认超时 2500 → 6000 ms。
修复后全段扫到 1 个 Podroid，新机自动挂到 `W:`（X/Y 保持不动）。

**验收**：`mount -AutoMode` `EXIT=0`（25 s），X/Y 保持、新机 W: 成功；
写探针 `PM_VERIFY_*.txt` 到 W: 等 12 s，手机侧 SSH `cat` 读回一致，
删除后 8 s 手机侧同步消失（非 VFS 缓存假象）。

### 9.9 续：第四台经 Tailscale 真隧道验证（2026-11-22 19:2x）

**验证方法**（人在家也能验隧道数据面）：`unmount -All` →
`mount -RemoteMode` 强制开子网路由并重挂 → 看 rclone 会话**源地址**是否
变成 `100.x` → W: 写探针手机侧读回 → `mount -AutoMode` 恢复。
只看托盘 / `BackendState` / `tailscale ping` 都不算，必须看数据面。

**硬判据全部通过**：
- `/24` 路由两条，Tailscale 那条 `NextHop=100.100.100.100 / metric 0`
  优先于本地 WLAN（`metric 256`）；
- 3 条 rclone 会话源地址 `100.64.0.2 → 192.168.1.106/.9/.11`；
- W: 写 `PM_TS_*.txt` 等 15 s，手机侧 `cat` 读回 `TUNNEL_OK_*` 一致，
  删除后 10 s 同步消失。**新机 W: 经隧道读写证实可用。**

**又暴露两个 bug（已修）**：
1. **手工 `-RemoteMode` 不写 `last_network_mode.txt`**：只有 `-AutoMode`
   写。手工切 Remote 后再点自动入口，`Resolve-AutoNetworkMode` 读到
   `prev=Home` 判「没变化」→ 保留隧道会话（盘还挂 100.x、绕道飞牛）。
   修复：`Invoke-Mount` 里手工 Remote 分支也写模式文件 `Remote`。
   **恢复现场时务必确认会话源地址回到本地 IP**，不能只看「挂上了」。
2. **两台 Podroid 卷名撞车**：卷名取机型名 `Podroid-Alpine3.24.2`，
   新旧两台同名 → 先挂的占住 WinFsp 卷，后挂的报
   `Cannot create WinFsp-FUSE file system (Status=80070050)`（=文件已存在）。
   修复：卷名追加设备 ID 尾 4 位（总长 ≤28），`Podroid-Alpine3.24.2-472` /
   `…-a2c8` 互不冲突。修复后 `mount -AutoMode` 四台全挂成功
   （X/Y/Z/W），四条会话源地址均 `192.168.1.101`、4 个 rclone 进程、
   RouteAll=false。

