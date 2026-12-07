#!/usr/bin/env python3
"""
restore_device.py —— 从备份的 host key 恢复设备登记（不联网、不碰手机）

为什么需要它
------------
`C:\\ProgramData\\PhoneMount\\devices.json` 里的设备条目会在某些操作后丢失
（例如手工编辑、清理、登记表被旧版本脚本重写）。丢失的直接后果是：
**盘符分配记录没了** —— 设备下次上线会被分配到另一个盘符，
用户桌面上"我的手机"变成了另一个字母。

好消息是**设备身份本身不依赖这张表**：
  · Termux：手机上有 `~/.phone-id`（含稳定随机 ID），开机后自动认回
  · 回退：SSH host key 指纹（重装 Termux 才变）
所以只需要把 host key 备份还原成登记表条目，设备就能认回原来的盘符。

用法
----
    python restore_device.py --hostkey <hostkey文件> --model "your-phone-model" \
                             --user u0_aXXX --host 192.168.1.107 --drive "X:"

    # 只看会恢复成什么，不写入
    python restore_device.py --hostkey <文件> --model "your-phone-model" --dry-run

hostkey 文件格式（每个一行）：
    [192.168.100.101]:8022 ssh-ed25519 AAAA...AAA
    或仅公钥部分：
    ssh-ed25519 AAAA...AAA

退出码：0 = 成功（或 dry-run 完成）；1 = 参数错误
"""

import argparse
import base64
import hashlib
import json
import os
import re
import sys

REGISTRY = r"C:\ProgramData\PhoneMount\devices.json"


def fingerprint_of(hostkey_material):
    """与 PhoneMount.ps1 的 Get-PhoneIdentity / Get-PodroidIdentity 完全一致的算法：

        SHA256( host key 的 base64 字符串 ) 的前 16 字节，十六进制小写

    注意：这**不是** ssh-keygen -lf 的标准 base64 格式。
    两者不可互换 —— 登记表里的 fingerprint 必须用本算法算，
    否则与设备回退路径生成的 ID 对不上。
    """
    key_part = hostkey_material.split()[-1]
    digest = hashlib.sha256(key_part.encode("utf-8")).digest()
    return "SHA256:" + digest.hex()[:32]


def stable_id_of(hostkey_material, kind):
    """回退路径的稳定 ID。与 Get-PhoneIdentity 的 'fp-' + 指纹前16位 一致。"""
    fp = fingerprint_of(hostkey_material)
    hex16 = fp[len("SHA256:"):][:16]
    if kind == "podroid":
        return "pd-" + hex16
    return "fp-" + hex16


def parse_hostkey_file(path):
    """读出文件里的 host key 公钥串。"""
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        text = f.read()
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split()
        # 形如 "[ip]:port ssh-ed25519 AAAA" 或 "ssh-ed25519 AAAA"
        if "ssh-ed25519" in line:
            idx = parts.index("ssh-ed25519")
            if len(parts) > idx + 1:
                return "ssh-ed25519 " + parts[idx + 1]
        if len(parts) >= 2 and parts[0].startswith("ssh-"):
            return parts[0] + " " + parts[1]
    raise SystemExit("在文件里找不到 ssh-ed25519 host key: " + path)


def main():
    ap = argparse.ArgumentParser(description="从 host key 备份恢复设备登记")
    ap.add_argument("--hostkey", required=True, help="host key 备份文件")
    ap.add_argument("--model", required=True, help="设备型号/显示名，如 'your-phone-model'")
    ap.add_argument("--user", default="", help="SSH 用户名（留空则稍后由 scan 自动探测）")
    ap.add_argument("--host", default="", help="当前 IP（可留空，之后 scan 会更新）")
    ap.add_argument("--port", type=int, default=8022)
    ap.add_argument("--drive", default="", help="盘符，如 'X:'；留空则自动分配")
    ap.add_argument("--kind", choices=["termux", "podroid"], default="termux")
    ap.add_argument("--dry-run", action="store_true", help="只显示结果，不写文件")
    args = ap.parse_args()

    if not os.path.exists(args.hostkey):
        print("找不到 host key 文件: " + args.hostkey)
        return 1

    hostkey = parse_hostkey_file(args.hostkey)
    fp = fingerprint_of(hostkey)
    dev_id = stable_id_of(hostkey, args.kind)

    remote_path = "/" if args.kind == "podroid" else "/storage/emulated/0"

    print("=" * 62)
    print("  设备登记恢复预览" if args.dry_run else "  设备登记恢复")
    print("=" * 62)
    print("  设备名称 : " + args.model)
    print("  设备类型 : " + args.kind)
    print("  稳定 ID  : " + dev_id)
    print("  指纹     : " + fp)
    print("  host key : " + hostkey[:56] + "...")
    print("  端口     : %d" % args.port)
    print("  远端路径 : " + remote_path)
    print("  盘符     : " + (args.drive or "(自动分配)"))

    if args.dry_run:
        print("\n[dry-run] 未写入任何文件。")
        return 0

    registry = {"version": 1, "devices": {}}
    if os.path.exists(REGISTRY):
        try:
            with open(REGISTRY, "r", encoding="utf-8-sig") as f:
                registry = json.load(f)
        except Exception as e:
            print("读取现有登记表失败(%s)，将新建" % e)
            registry = {"version": 1, "devices": {}}

    if "devices" not in registry or not isinstance(registry["devices"], dict):
        registry["devices"] = {}

    existing = registry["devices"].get(dev_id, {})
    entry = {
        "id": dev_id,
        "name": existing.get("name") or args.model,
        "model": existing.get("model") or args.model,
        "user": args.user,
        "port": args.port,
        "host": args.host or existing.get("host", ""),
        "hostkey": hostkey,
        "fingerprint": fp,
        "drive": args.drive or existing.get("drive", ""),
        "kind": args.kind,
        "remotepath": remote_path,
        "firstSeen": existing.get("firstSeen", ""),
        "lastSeen": existing.get("lastSeen", ""),
    }
    registry["devices"][dev_id] = entry

    os.makedirs(os.path.dirname(REGISTRY), exist_ok=True)
    with open(REGISTRY, "w", encoding="utf-8") as f:
        json.dump(registry, f, indent=4, ensure_ascii=False)

    print("\n[OK] 已写入 " + REGISTRY)
    print("     设备上线后运行 `PhoneMount.ps1 mount` 即可认回该盘符。")
    return 0


if __name__ == "__main__":
    sys.exit(main())
