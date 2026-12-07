# iPhone 挂载可行性评估（2026-11-04）

> 结论先行：**未越狱的 iPhone 做不到「完整存储当网盘」，且这不是工具问题，是 iOS 沙盒的硬边界。**
>
> 本文档是调研存档，防止将来重复调研。**本项目当前不扩展 iPhone 支持。**

---

## 一、需求澄清

提问：苹果手机可以挂载吗？

明确后的实际需求：
- **「完整存储当网盘用」** —— 手机存储在电脑上表现为一个可读写的盘符
- 自用场景，暂不纳入售卖产品线

这两点决定了下面所有判断。

---

## 二、为什么未越狱 iPhone 做不到

### iOS 暴露给电脑的三种协议，都有硬边界

| 协议 | 谁在用 | 能访问什么 | 边界 |
|---|---|---|---|
| **PTP**（图片传输协议） | Windows 资源管理器 | 仅 `DCIM`（相机胶卷） | 只能看照片视频，其他一律看不到 |
| **AFC**（Apple File Conduit） | iTunes / Apple Devices | 各 App 的 `Documents` 共享区 | 沙盒内，**不是整个存储** |
| **Apple File Conduit 2 (afc2)** | 第三方工具 | 整个文件系统 | **必须越狱**才能装 |

关键事实（多方交叉验证）：
- iPhone **不提供 MTP**，与安卓的「内部存储」体验完全不同
- 资源管理器里 iPhone 只显示为「Apple iPhone」设备 → `Internal Storage → DCIM`，
  看不到 App 数据、短信、备忘录、系统文件
- 想看到「App 数据在手机哪个路径」，需要第三方工具（iMazing / 3uTools / iExplorer），
  而这些工具的能力恰恰建立在 **afc2** 之上 —— 而 afc2 **必须越狱**

### rclone 侧验证（本地实测，2026-11-04）

```
rclone v1.75.2 后端清单中搜索 apple|ios|afc|ptp|dcim → 无匹配
```

**rclone 没有 AFC / PTP / Apple 后端**，所以**不存在一条 rclone 路径能直连 iPhone**。
这意味着即使想用现有的 rclone+WinFsp 架构，也必须先在 iPhone 侧提供一个
rclone 能理解的协议出口（SFTP / WebDAV / SMB）。

---

## 三、三条可能路径的评估

### 路径 A：越狱 + OpenSSH + SFTP —— 唯一能做「完整存储」的

原理：越狱后装 OpenSSH → 得到 SFTP 服务 → **rclone 用 `sftp` 后端挂载**
→ 与现有安卓方案**共用同一条 rclone+WinFsp 链路**，电脑端代码几乎不用改。

2026 年的现实（多方交叉验证）：

| 机型 | 越狱可行性 |
|---|---|
| iPhone X 及更早（A11 及以下） | ✅ palera1n。**checkm8 是 BootROM 漏洞，写在只读硬件里，苹果永远无法用软件修补**，支持到 iOS 26.x |
| iPhone XR 及更新（A12+） | ❌ iOS 17 / 18 / 26 / 27 **均无公开越狱**。Dopamine 最高只到 16.7.x，且无法降级 |

**额外代价**：
- palera1n 是**半越狱（semi-tethered）**——每次手机重启（断电/强制重启）后，
  都要重新连电脑跑一遍 palera1n 才能恢复 SSH
- palera1n 需要 **Mac 或 Linux** 主机（Windows 不在官方支持列表）
- A10/A11 设备越狱状态下**必须禁用密码锁**（或先抹除设备）
- 越狱本身有稳定性与安全风险，且影响 Apple 保修

结论：**技术上成立，但代价大、机型限制硬。** 只有当手上有 iPhone X 或更早的老机器时才值得。

### 路径 B：第三方 App 开 WebDAV 服务器 —— 未越狱可行，但不是「完整存储」

原理：iPhone 装 **Documents by Readdle**（免费）→ 控制中心开启 WebDAV 服务器
→ rclone 用 **`webdav` 后端**挂载成盘符。

**本地已验证可行性**：
```
rclone help backend webdav  → 可用
  --webdav-url / --webdav-vendor / --webdav-user / --webdav-pass / --webdav-bearer-token
```
rclone 的 webdav 后端支持 user/pass 或 bearer token，Readdle 的 WebDAV 用普通
账号密码即可。

**关键限制（必须对用户讲清）**：
- WebDAV 暴露的是 **Documents App 自己的沙盒存储区**，**不是整台 iPhone 的存储**
- 照片在 `DCIM`，不在 Documents 区 → **照片看不到**，除非先在 iOS「文件」App 里
  把照片拷进 Documents（这就没有「当网盘」的意义了）
- iOS 锁屏或 App 被挂起时，WebDAV 连接会断
- Documents App 的存储也占 iPhone 空间

结论：**能挂成盘符、能双向读写，但只能读写 Documents 区，不是完整存储。**
对于「把手机当网盘」这个诉求，属于**部分满足**。

### 路径 C：iCloud Drive / iCloud for Windows —— 最省事，但不是「挂载」

- iCloud for Windows（Microsoft Store）安装后，文件资源管理器左侧出现 iCloud Drive
- 自动同步，**是同步不是挂载**（本地有副本，占电脑空间）
- 免费额度 5GB，且**只同步 iCloud Drive 里的内容**，不含「我的 iPhone」本地文件
- 不满足「手机存储即网盘」的诉求，但**对照片/文档备份场景够用**

---

## 四、方案对比

| 方案 | 完整存储 | 越狱 | 稳定性 | 实现成本 | 适合 |
|---|---|---|---|---|---|
| A. 越狱+SFTP | ✅ 全文件系统 | 需要 | 半越狱，重启即失效 | 复用现有 rclone 链路，改动小 | 有老 iPhone X 及更早 |
| B. Documents+WebDAV | ❌ 仅 Documents 区 | 不需要 | 中（锁屏会断） | 中（新增 webdav 后端分支） | 只想读写文档 |
| C. iCloud for Windows | ❌ 仅 iCloud 内容 | 不需要 | 高 | 零（装软件即可） | 照片/文档自动备份 |
| D. Apple Devices + USB | ❌ 仅 DCIM + App 共享区 | 不需要 | 高 | 零 | 只要照片 |

---

## 五、最终结论与建议

**对「完整存储当网盘」这个诉求：**

- 手里是 **iPhone X 或更早** → 路径 A 可行（palera1n + OpenSSH + rclone sftp），
  电脑端可复用现有 `PhoneMount.ps1` 的 sftp 分支
- 手里是 **iPhone XR 及更新**（大概率） → **没有公开越狱，做不到完整存储**。
  现实选择是路径 B（部分存储）或路径 C（iCloud 同步）

**产品决策（本项目）：**
- 当前**不扩展 iPhone 支持**。理由：
  1. 主流机型（A12+）无解，无法做成可售卖的通用功能
  2. 未越狱路径都绕不开「用户必须在手机上装 App / 开开关」，
     与安卓「装 Termux 跑脚本」的可复制性差很多
  3. 唯一完整方案依赖越狱，不适合对外销售
- 若日后要自用支持，**路径 A 的电脑端改动极小** —— rclone 的 sftp 后端已就绪，
  只需在设备登记里增加一种「越狱 iPhone」类型 + 端口 22 + 用户名 mobile/root

---

## 六、如果要做，最小改动清单（路径 A，供日后参考）

1. 手机侧：palera1n 越狱 → Sileo 装 openssh → 改端口（避免与 22 冲突可保持 22）
   → 装 openssh 后 `/usr/bin/sshd` 默认监听 22，用户名 `mobile`（沙盒）或 `root`
2. 电脑侧 `PhoneMount.ps1`：
   - `Get-ScanTargets` 增加 22 端口探测（与 8022 并列）
   - `devices.json` 增加 `protocol` 字段区分 sftp-Android / sftp-iOS
   - iOS 的 remote path 是 `/var/mobile/Media`（照片视频）或 `/` （完整，越狱 root）
   - `host_keys` 指纹机制同样适用
3. 关键差异：iOS **没有稳定的设备 ID 文件**机制，`~/.phone-id` 那套要另想办法
   （可用 `ideviceinfo -uUDID` 或 host key 指纹）

---

## 七、本机现状（2026-11-04 实测）

| 项 | 状态 |
|---|---|
| Apple Mobile Device USB 驱动 | **已安装**（3 个设备实例，状态 `Unknown` —— 历史残留，非当前连接的设备） |
| iCloud for Windows | ❌ 未安装 |
| Apple Devices 应用（Win11 替代 iTunes） | ❌ 未安装 |
| Bonjour 服务 | 存在但 `Stopped` |
| 局域网内的 iOS 设备 | ❌ 无（mDNS 扫描只发现一台 TimeCapsule 路由） |

**结论**：本机目前**没有 iPhone 在用**，也没有任何 iOS 相关软件环境。
若日后自用，走官方路径（照片/文档）需先装 Apple Devices 或 iCloud；
走路径 A（越狱+SFTP）则只需装 palera1n + Sileo，**电脑端不需要任何 Apple 驱动**
（走的是纯 SSH，与安卓完全同构）。

---


## 参考来源

- rclone 后端清单与 webdav/sftp 能力 —— 本地实测 `rclone help backend`（v1.75.2）
- iOS 越狱现状（2026-10）—— applefirmwares.com / theapplewiki.com / ipswdl.com
- iOS 文件访问协议边界 —— laptopjudge.com、dblabsapps.com、tsight.io
- Readdle Documents WebDAV —— readdle.com 官方文档、support.readdle.com
