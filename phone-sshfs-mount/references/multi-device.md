# 多设备管理

## 盘符分配规则

盘符池顺序：`Z → Y → X → W → V → U → T → S`

- 设备**首次挂载**时从池子里取第一个空闲盘符
- 之后**固定不变**，写进 `devices.json`
- IP 变化、手机重启都不影响绑定
- 卸载后盘符释放，下次挂载同一设备仍回到原盘符

排除规则：物理光驱、以及非本工具创建的映射盘不会被占用。

## 设备身份

| 来源 | 稳定性 | 说明 |
|---|---|---|
| `~/.phone-id` 的 `id` | 高（重装系统才变） | 手机端生成的 16 字节随机十六进制，**推荐** |
| SSH host key 指纹 | 高（重装系统才变） | 无 `phone-id` 时的回退方案 |

**不能靠 SSH 用户名区分设备**：Termux 的 sshd 不校验用户名，
`u0_aXXX` 与 `u0_aXXX` 登录后 `id -un` 都是同一个用户。

**但用户名必须实时探测**：Termux 的 Android uid（`u0_aXXX`）**每台设备、
每次重装都可能不同**。写死 `u0_aXXX` 会导致新设备直接
`Permission denied (publickey)`。正确做法是先用任意用户名（`probe`）
连进去（sshd 忽略用户名、只校验公钥），再 `id -un` 取真实值。
脚本的 `Get-TermuxUser` 就是干这个的 —— **加新手机时这是最常见的失败点**。

**不能靠 IP 区分**：DHCP 会变。

**不能靠 `getprop ro.serialno`**：MIUI 下返回空。

## 局域网里有"不是本项目手机"的设备

`scan` 会区分三类状态，避免把陌生设备误认成手机：

| 状态 | 判定 | 处理 |
|---|---|---|
| 正常列入表格 | 公钥已授权 | 直接挂载 |
| `denied` | 8022 端口通、SSH 认证被拒 | 该设备未写入本机公钥 → 跑 `setup_phone.sh` |
| `unreachable` | 8022 端口通、SSH 握手失败 | sshd 未启动，或重装后密钥已变 |

**辨伪方法**：看 SSH banner。本项目的 Termux 手机是 `SSH-2.0-OpenSSH_10.6`；
若见到 `OpenSSH_10.2` 且 host key 指纹与已登记设备完全不同，
那是另一台独立设备（可能是开发机或别的路由），按未授权设备处理。

## 多台手机的完整流程

```
手机 A ── setup_phone.sh ──┐
手机 B ── setup_phone.sh ──┼── 电脑 ── scan ── mount ── Z:/Y: 各自对应
手机 C ── setup_phone.sh ──┘
```

每台手机各自执行一次 `setup_phone.sh`（用**同一个**电脑公钥即可，
这样电脑无需为每台手机单独配密钥）。

电脑侧只需：

```powershell
PhoneMount.ps1 scan     # 一次性列出所有在线手机
PhoneMount.ps1 mount    # 全部挂载，按池顺序分配盘符
```

## 只挂载其中一台

```powershell
PhoneMount.ps1 mount -Device fp-f050b7c06f8146a2
```

`-Device` 支持设备 ID 或型号名片段匹配。

## 单独挂载到指定盘符

```powershell
PhoneMount.ps1 mount -Device fp-f050b7c06f8146a2 -Drive W:
```

## 状态管理

```powershell
PhoneMount.ps1 status     # 表格：名称/型号/IP/盘符/状态/进程号
PhoneMount.ps1 unmount    # 卸载全部
PhoneMount.ps1 unmount -Device fp-f050b7c06f8146a2   # 卸载指定
```

## 加手机时的注意事项

1. **公钥不用换**：所有手机共用电脑的 `id_ed25519`。
2. **IP 变了不用管**：下次 `scan` 自动重新识别。
3. **盘符不会冲突**：池顺序分配，已分配的保留。
4. **存储权限每台都要授权**：这是 Android 机制，无法批量。
5. **MIUI 后台限制**：每台都要加电池优化白名单，否则 sshd 会被杀。
   白名单设置是**按应用**的，装一次 Termux 只需设一次，
   但每台新手机都要重复操作。
6. **Termux uid 可能不同**：不要在电脑上写死用户名，脚本会自动探测
   （见上文「设备身份」章节）。
7. **重装 Termux 后要重跑 setup_phone.sh**：Termux 重装会换 Android uid，
   且 `~/.ssh/authorized_keys` 与 `~/.phone-id` 全丢，host key 也会重新生成。
   重跑脚本即可重新绑定到**同一个盘符**（因为 host key 指纹变了，
   此时会分配新盘符，旧的绑定需要手工清理 `devices.json`）。

## 性能提示

- rclone 的 `--vfs-cache-mode minimal` 提供必要的随机写支持，
  代价是小文件写入有 5 秒左右的缓存延迟（可见于日志
  `vfs cache: queuing for upload in 5s`）。
- 传大文件时优先用 `rclone copy` 直传，而非拖拽进盘符。
- `--sftp-disable-concurrent-reads` 在 Android 上更稳（并发读容易触发
  Termux sshd 的连接限制）。

## 跨网络访问（进阶）

当前方案要求电脑与手机同网段。跨网段（如手机走热点、电脑走宽带）需要额外
组网方案：

- **Tailscale**：官方 APK 需从 Play 商店获取，境内外可用性不稳定
- **自建 WireGuard**：需要手机有 root 或内核模块支持

组网打通后，rclone 只需把 `host` 改成 Tailscale 分配的 IP 即可，
其余配置完全不变。
