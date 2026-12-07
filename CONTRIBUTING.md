# 贡献指南

## 最重要的一件事：补坑

这个项目最有价值的部分不是代码，是 **`references/troubleshooting.md` 里的实战踩坑记录**。

这些坑的特征是：**你在自己机器上不会遇到**（因为你的手机型号、ROM 版本、网络环境都不一样），但换一台设备、换个环境就会踩。所以：

- 踩到新坑 → 提 Issue 或直接改 `references/troubleshooting.md`
- 补坑时请写清楚这四件事：
  1. **症状**：看到什么现象（贴原始报错）
  2. **根因**：为什么会这样
  3. **解法**：具体命令
  4. **适用边界**：什么机型/ROM/版本下成立，什么情况下不适用

> 不要求你写得"漂亮"，要求"**可复现**"。半年后你自己看不懂的坑，对别人更没用。

## 提交规范

- 一个 PR 解决一件事
- 提交信息用中文或英文均可，格式：`fix: 修正 xxx 时的盘符分配` / `docs: 补充 xxx 机型踩坑`
- 脚本改动请在 PR 描述里贴出**验证步骤**和**验证输出**

## 改动脚本时的硬性要求

改动前先读 `references/troubleshooting.md`，那里记录了很多"看起来可以改、其实会坏"的地方，例如：

| 不要动 | 原因 |
|---|---|
| `--network-mode` | 去掉后删除文件必失败 |
| `--vfs-cache-mode minimal` | 换成别的值会连写都被拒 |
| `--file-perms` | 加了 0777 会导致写入被拒 |
| `ProcessStartupInformation` 的 `ShowWindow=0` + `CreateFlags=8` | 去掉后关终端即掉盘 |
| 探针文件名随机生成 | 改成固定名会让整批设备判为挂载失败 |
| `Get-TermuxUser` 的探测逻辑 | 写死用户名会导致换机即失败 |

**改动后必须验证**：

```powershell
# 语法检查
powershell -NoProfile -Command "$e=$null; [void][System.Management.Automation.Language.Parser]::ParseFile('scripts\PhoneMount.ps1',[ref]$null,[ref]$e); if($e){$e[0].Message; exit 1} else {'PS OK'}"

# 功能自检（会真实扫描局域网）
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\PhoneMount.ps1 doctor
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\PhoneMount.ps1 scan
```

## 隐私要求

**提交前自查**，PR 里出现以下内容会被要求整改：

- 真实内网 IP（请用 `192.168.1.100` 这类示例地址）
- 真实 SSH 主机密钥 / 指纹（`SHA256:...`）
- 真实 Termux 用户名（`u0_a` + 数字）
- 个人路径（`C:\Users\你的用户名\...`）
- 设备序列号、IMEI、账号名、token

仓库根目录的 `脱敏.py`（维护者侧工具，不随技能发布）演示了完整的替换规则，可以参考。

## 提 Issue 时附上信息

```
- 操作系统：Windows 11 23H2
- PowerShell 版本：5.1 / 7.x
- rclone 版本：rclone version
- WinFsp：是否安装
- 手机型号 + Android 版本 + ROM（MIUI/ColorOS/原生）
- Termux 来源：GitHub / F-Droid
- 症状与原始报错
```

**别删掉你的 IP 和用户名再贴日志** —— 那会让排障变得不可能。敏感信息由维护者处理。
