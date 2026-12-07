# 手机端准备指南（每台手机做一次）

## 前置条件

- Android 手机，已装 **Termux**（建议 GitHub 官方 arm64 专用包）
- 手机与电脑在**同一 Wi-Fi**
- 电脑已执行 `PhoneMount.ps1 setup`（生成公钥）

## 安装 Termux

优先从 **GitHub Releases** 下载对应架构的 APK：

```
https://github.com/termux/termux-app/releases
```

选 `termux-app_xxx_arm64-v8a-debug.apk`（或 `-release`）。

**不要用 F-Droid 的 universal 包**：MIUI 解析超限会报「安装包解析出错」，
且 F-Droid 与 GitHub 签名不同，三件套混装会导致 Termux:API 无法调起主程序。

可选但推荐：

- **Termux:API** —— 提供 `termux-setup-storage` 等系统接口
- **Termux:Boot** —— 开机自启 sshd

## 首次部署

### 方式一：直接在 Termux 里粘贴（最简单）

1. 电脑执行 `PhoneMount.ps1 setup`，复制它打印的公钥整行
2. 把 `setup_phone.sh` 的内容复制到手机 Termux（或用方式二传文件）
3. 执行：

```bash
bash setup_phone.sh --pubkey "ssh-ed25519 AAAA... 你的电脑名"
```

### 方式二：先用 USB/无线 adb 传文件

```bash
adb push setup_phone.sh /data/local/tmp/
adb shell run-as com.termux cp /data/local/tmp/setup_phone.sh .
```

（`/data/local/tmp` 对 Termux 用户不可写，必须先 `run-as` 复制到 home）

然后在 Termux 里：

```bash
bash setup_phone.sh --pubkey "ssh-ed25519 AAAA..."
```

## 脚本做了什么

| 步骤 | 内容 |
|---|---|
| 1 | 安装 openssh（已装则跳过） |
| 2 | 生成 SSH 主机密钥（`ssh_host_ed25519_key`） |
| 3 | 写入 `~/.ssh/authorized_keys` 并设权限 700/600，自动去重 |
| 4 | 配置 sshd：端口 8022、监听 0.0.0.0、仅公钥认证、`Subsystem sftp internal-sftp` |
| 5 | 部署 `~/.termux/boot/start-sshd`（开机自启 + 20 秒保活 + wake lock） |
| 6 | 生成 `~/.phone-id`（设备身份：随机 ID、机型、host key 指纹） |
| 7 | 申请存储权限（`termux-setup-storage`，需手动点「允许」） |

## 完成后检查

在手机上执行：

```bash
pgrep -x sshd          # 应输出进程号
cat ~/.phone-id        # 应显示 id / model / user / fp
ls ~/storage/shared    # 有输出说明存储权限已授予
```

在电脑上执行：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\PhoneMount.ps1 scan
```

应能看到该手机的 ID、IP、型号。

## 常见问题

**Q: 手机上 Termux 被系统杀掉怎么办？**

这是 MIUI/ColorOS 等国产 ROM 上最常见的问题。脚本已内置三重保活：

1. `~/.termux/boot/start-sshd` —— 15 秒轮询，sshd 一挂立刻拉起
2. `termux-wake-lock` —— 阻止 CPU 进入 idle，避开 idle killer
3. `termux-job-scheduler` 每 15 分钟 —— 即使 Termux 整个被冻结，
   Android 也会定时把它唤醒并复活 sshd

但这三重保活**都依赖 Termux 进程能被唤醒**。如果你发现手机锁屏几小时后
电脑就连不上，必须做下面的系统级设置：

### MIUI / HyperOS 必做设置（关键）

按顺序设置，缺一不可：

| 步骤 | 路径 | 操作 |
|---|---|---|
| 1 | 设置 → 应用设置 → 应用管理 → Termux → 省电策略 | 选 **「无限制」**（不要选"智能限制"） |
| 2 | 设置 → 应用设置 → 应用管理 → Termux → 自启动 | **开启**「自启动」 |
| 3 | 设置 → 应用设置 → 应用管理 → Termux → 其他权限 | 允许「后台弹出界面」 |
| 4 | 设置 → 应用设置 → 应用管理 → Termux → 省电策略 → 深度睡眠 | 允许 Termux 进入深度睡眠时仍可被唤醒 |
| 5 | 最近任务界面 | **下拉 Termux 卡片加锁**（下拉卡片 → 锁图标），防止一键清理时被划掉 |
| 6 | 设置 → 应用设置 → 应用管理 → Termux → 通知 | 允许通知（脚本用 Termux:Boot 反馈状态） |

其他 ROM 对应位置：

- **ColorOS / realme / 一加**：设置 → 电池 → 应用耗电管理 → Termux → 允许后台运行 + 允许自启动
- **OriginOS / vivo**：设置 → 电池 → 后台高耗电 → 允许 Termux
- **EMUI / 华为**：应用启动管理 → Termux → 手动管理，三个开关全开
- **原生 Android**：几乎不需要额外设置

### 验证保活是否生效

```bash
# 在手机 Termux 里
pgrep -x sshd            # 应有输出
termux-wake-lock && echo "wake lock OK"    # 应显示 wake lock OK
```

手机**锁屏放置 1 小时后**，在电脑上执行：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\PhoneMount.ps1 scan
```

仍能扫到即说明保活生效。

**Q: 换了 Wi-Fi 找不到手机？**
正常。重新执行 `scan` 即可——设备靠 `~/.phone-id` 里的稳定 ID 识别，
不依赖 IP，IP 变了盘符绑定也不丢。

**Q: 提示存储权限未授权？**
在 Termux 里手动跑 `termux-setup-storage`，弹窗点「允许」。
这是 Android 安全机制，无法自动化。

**Q: 可以用密码登录吗？**
不建议。脚本只开公钥认证。若必须用密码，sshd_config 里把
`PasswordAuthentication yes` 打开，同时 `sshd_config` 的 `AllowUsers` 要放开。

## 进阶：装完整 Linux 发行版

挂载只是通道之一。若要在手机上跑完整 Linux：

```bash
pkg install proot-distro
proot-distro install debian
proot-distro login debian
```

容器内访问手机存储：

```bash
proot-distro login debian --bind $HOME/storage/shared:/mnt/phone
```

**注意**：proot 进程树不能脱离会话，父进程退出整棵树被回收。
常驻服务要用 tmux 承载。
