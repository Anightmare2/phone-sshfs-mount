#!/usr/bin/env python
# -*- coding: utf-8 -*-
"""
ensure_phone.py - 确保手机侧 sshd 活着且处于正确的 SELinux 上下文

为什么要这个脚本：
  1. sshd 随 adb / SSH 会话结束被杀 -> 手机失联。
     解法：看门狗用 setsid 脱离会话常驻（见 ensure_sshd.sh）。
  2. sshd 若是用 `adb shell run-as` 拉起的，会落在 runas_app 域，
     /storage/emulated/0 直接 Permission denied，挂载上去是空盘。
     解法：必须让 sshd 在 Termux 应用自身上下文（untrusted_app）里启动。

唯一可靠的免交互通道是「用 Termux 自己启动的 tmux server 新建会话」：
  tmux server 在 Termux 进程内（untrusted_app），fork 出的会话继承同一上下文。
  （run-as 上下文里自己起的 tmux server 是错的域，必须连真实 socket）

用法:
  python ensure_phone.py --all
  python ensure_phone.py --host 192.168.1.101
  python ensure_phone.py --all --dry-run
"""
from __future__ import annotations

import argparse
import glob
import json
import os
import re
import socket
import subprocess
import sys
import time

try:
    import paramiko
except ImportError:
    print("[X] 需要 paramiko: pip install paramiko", file=sys.stderr)
    sys.exit(2)

HERE = os.path.dirname(os.path.abspath(__file__))
ENSURE_SH = os.path.join(HERE, "ensure_sshd.sh")
PHONE_MOUNT_HOME = os.environ.get("PHONE_MOUNT_HOME", r"C:\ProgramData\PhoneMount")
DEVICES_JSON = os.path.join(PHONE_MOUNT_HOME, "devices.json")
SSH_PORT = 8022
SSH_TIMEOUT = 8

# Termux 侧的固定路径
TUX = "/data/data/com.termux/files/usr"
TUX_HOME = "/data/data/com.termux/files/home"
RUN_AS = ["run-as", "com.termux", f"{TUX}/bin/bash", "-s"]

GREEN, RED, YELLOW, DIM, RESET = "\033[32m", "\033[31m", "\033[33m", "\033[90m", "\033[0m"


def info(msg):
    print(msg)


def ok(msg):
    print(f"{GREEN}[OK]{RESET} {msg}")


def bad(msg):
    print(f"{RED}[X]{RESET} {msg}")


def warn(msg):
    print(f"{YELLOW}[!]{RESET} {msg}")


def dim(msg):
    print(f"{DIM}    {msg}{RESET}")


# ----------------------------------------------------------------- SSH
def ssh_keys():
    cands = [
        os.path.join(PHONE_MOUNT_HOME, "keys", "id_ed25519"),
        os.path.expanduser("~/.ssh/id_ed25519"),
    ]
    return [c for c in cands if os.path.isfile(c)]


def ssh_connect(host, port=SSH_PORT, user=None, timeout=SSH_TIMEOUT):
    """返回 (client, err)。user 可为 None（Termux 不校验用户名）。"""
    for key in ssh_keys():
        try:
            cli = paramiko.SSHClient()
            cli.set_missing_host_key_policy(paramiko.AutoAddPolicy())
            # Termux 的 sshd 不校验用户名、只校验公钥，故此处用任意占位名即可；
            # 真实用户名由 id -un 探测得到。
            cli.connect(host, port=port, username=user or "probe",
                        key_filename=key, timeout=timeout, banner_timeout=timeout,
                        auth_timeout=timeout, look_for_keys=False, allow_agent=False)
            return cli, None
        except Exception as exc:
            try:
                cli.close()
            except Exception:
                pass
            last = exc
    return None, str(last) if "last" in dir() else "connect failed"


def ssh_run(cli, cmd, timeout=25):
    _, out, err = cli.exec_command(cmd, timeout=timeout)
    o = out.read().decode("utf-8", "replace")
    e = err.read().decode("utf-8", "replace")
    return o, e


def ssh_push_script(cli, script_path, extra_args=""):
    """把本地脚本通过 SSH stdin 送到手机执行。"""
    with open(script_path, "rb") as fh:
        data = fh.read()
    cmd = f"{TUX}/bin/bash -s {extra_args}".strip()
    _, out, err = cli.exec_command(cmd, timeout=90)
    out.channel.sendall(data)
    out.channel.shutdown_write()
    o = out.read().decode("utf-8", "replace")
    e = err.read().decode("utf-8", "replace")
    return o, e


# ----------------------------------------------------------------- ADB
def find_adb():
    cands = []
    env = os.environ.get("PHONE_MOUNT_ADB")
    if env:
        cands.append(env)
    cands.append("adb")
    for base in glob.glob(os.path.expandvars(
            r"%LOCALAPPDATA%\Microsoft\WinGet\Packages\Google.PlatformTools*")):
        cands.append(os.path.join(base, "platform-tools", "adb.exe"))
    for c in cands:
        try:
            if c == "adb":
                r = subprocess.run(["adb", "version"], capture_output=True, timeout=10)
                if r.returncode == 0:
                    return "adb"
            elif os.path.isfile(c):
                return c
        except Exception:
            pass
    return None


def adb_run(adb, serial, args, stdin_bytes=None, timeout=90):
    cmd = [adb]
    if serial:
        cmd += ["-s", serial]
    cmd += args
    try:
        r = subprocess.run(cmd, input=stdin_bytes, capture_output=True, timeout=timeout)
        return r.returncode, r.stdout.decode("utf-8", "replace"), r.stderr.decode("utf-8", "replace")
    except subprocess.TimeoutExpired:
        return 124, "", "timeout"
    except Exception as exc:
        return 1, "", str(exc)


def adb_devices(adb):
    rc, out, _ = adb_run(adb, None, ["devices"], timeout=20)
    devs = []
    for line in out.splitlines():
        line = line.strip()
        if not line or line.startswith("List of"):
            continue
        parts = line.split()
        if len(parts) >= 2 and parts[1] == "device":
            devs.append(parts[0])
    return devs


def adb_model(adb, serial):
    rc, out, _ = adb_run(adb, serial, ["shell", "getprop", "ro.product.model"], timeout=20)
    return out.strip().replace("\r", "")


def adb_shell_script(adb, serial, script_bytes, timeout=120):
    """run-as com.termux bash -s  <- script"""
    return adb_run(adb, serial, ["shell", "run-as", "com.termux", f"{TUX}/bin/bash", "-s"],
                   stdin_bytes=script_bytes, timeout=timeout)


def adb_ensure_via_tmux(adb, serial, model, dry_run=False):
    """
    ADB 通道：把 ensure_sshd.sh 落到手机 Termux 家目录，
    再用「Termux 自己启动的 tmux server」新建会话执行它。
    这样脚本运行在 untrusted_app 上下文，sshd 也就在正确上下文里。
    """
    with open(ENSURE_SH, "rb") as fh:
        payload = fh.read()

    remote = f"{TUX_HOME}/.phone_mount_ensure.sh"

    # 1) 落盘（用 run-as stdin，避免 /data/local/tmp 的 SELinux 问题）
    writer = (
        "#!/data/data/com.termux/files/usr/bin/bash\n"
        "cat > %s <<'PHONEMOUNT_EOF'\n" % remote
    ).encode("utf-8") + payload + b"\nPHONEMOUNT_EOF\nchmod 700 %s\n" % remote.encode("utf-8")
    rc, out, err = adb_shell_script(adb, serial, writer)
    if rc != 0:
        return False, f"写入脚本失败: {err.strip()[:200]}"

    # 2) 杀掉旧 sshd 与旧看门狗（否则旧上下文的那个会被重新拉起）
    killer = (
        "#!/data/data/com.termux/files/usr/bin/bash\n"
        f"pkill -x sshd 2>/dev/null\n"
        f"pkill -f '{TUX_HOME}/.termux/boot/start-sshd' 2>/dev/null\n"
        "sleep 1\n"
        "exit 0\n"
    ).encode("utf-8")
    adb_shell_script(adb, serial, killer)

    # 3) 用真实 tmux socket 新建会话执行 —— 关键：继承 Termux 应用上下文
    sock = f"{TUX}/var/run/tmux-10249/default"
    tmux_cmd = (
        "#!/data/data/com.termux/files/usr/bin/bash\n"
        f"rm -f {TUX_HOME}/.phone_mount_ensure_result.txt\n"
        f"if [ -S {sock} ]; then\n"
        f"  {TUX}/bin/tmux -S {sock} new-session -d -s phonemount_ensure {remote} --restart\n"
        f"  echo TMUX_OK\n"
        "else\n"
        "  echo NO_TMUX_SOCKET\n"
        "fi\n"
    ).encode("utf-8")
    rc, out, err = adb_shell_script(adb, serial, tmux_cmd)
    if "TMUX_OK" not in out:
        # 没有 tmux server：退而求其次，直接在 run-as 上下文执行
        # （sshd 能起来，但会落在 runas_app 域，存储不可读，需后续用 Termux 内手动重启）
        warn(f"{model}: 没有可用的 tmux server，退回 run-as 直接执行")
        rc2, o2, e2 = adb_shell_script(adb, serial, payload + b"\n--restart\n")
        return ("PORT_OPEN" in o2 or "sshd=yes" in o2), "runas-fallback: " + o2.strip()[:300]

    # 4) 等结果文件
    result = ""
    for _ in range(20):
        time.sleep(1)
        rc, out, err = adb_run(adb, serial,
                               ["shell", "run-as", "com.termux", "cat",
                                f"{TUX_HOME}/.phone_mount_ensure_result.txt"], timeout=20)
        result = out.strip()
        if result:
            break
    return ("port=yes" in result), result or "no result file"


# ----------------------------------------------------------------- 上下文校验
def check_context(cli):
    """返回 (ok, 详情)。必须不是 runas_app 域，否则存储不可读。"""
    out, _ = ssh_run(cli, "id -Z 2>/dev/null; echo ---; ls /storage/emulated/0 2>/dev/null | head -3; echo ---; ls /storage/emulated/0 2>/dev/null | wc -l")
    parts = out.split("---")
    ctx = parts[0].strip() if parts else ""
    listing = parts[1].strip() if len(parts) > 1 else ""
    count = parts[2].strip() if len(parts) > 2 else "?"
    if "runas_app" in ctx:
        return False, f"上下文错误 {ctx}（存储不可读，需重启 sshd）"
    if ctx and "untrusted_app" not in ctx:
        return True, f"上下文 {ctx}"
    return True, f"上下文 {ctx}，/storage/emulated/0 可读 {count} 项"


# ----------------------------------------------------------------- 设备发现
def known_devices():
    out = []
    try:
        with open(DEVICES_JSON, "r", encoding="utf-8-sig") as fh:
            data = json.load(fh)
        for d in data.get("devices", {}).values():
            if d.get("host"):
                out.append((d["host"], d.get("model") or d.get("name") or "?"))
    except Exception:
        pass
    return out


def scan_subnet(base="192.168.1"):
    found = []
    for i in range(1, 255):
        host = f"{base}.{i}"
        try:
            with socket.create_connection((host, SSH_PORT), timeout=0.8):
                found.append(host)
        except Exception:
            pass
    return found


# ----------------------------------------------------------------- 主流程
def ensure_one(host, label, adb, dry_run=False):
    info(f"\n=== {label}  ({host}) ===")

    cli, err = ssh_connect(host)
    if cli:
        good, detail = check_context(cli)
        dim(f"SSH 可连 · {detail}")
        if good:
            # 上下文正确：直接在 SSH 里跑（sshd 子孙继承同一上下文）
            o, e = ssh_push_script(cli, ENSURE_SH)
            for line in (o or "").splitlines():
                if line.startswith("ENSURE_RESULT") or line.startswith("sshd="):
                    dim(line)
            if e and e.strip():
                dim("stderr: " + e.strip()[:300])
            cli.close()
            if "port=yes" in o or "port=yes" in (e or ""):
                ok("sshd 正常")
                return True
            warn("ensure 脚本未报告 port=yes")
            return False
        cli.close()
        warn(f"SSH 可连但 {detail}")
    else:
        dim(f"SSH 连不上：{err}")

    # SSH 不通 / 上下文不对 -> 走 ADB + tmux
    if not adb:
        bad("没有 ADB 通道。请把手机用 USB 连电脑并开启 USB 调试，或在手机 Termux 里手动执行：")
        dim("bash ~/.termux/boot/start-sshd")
        return False

    devs = adb_devices(adb)
    if not devs:
        bad("没有已连接的 ADB 设备")
        return False

    target = None
    for serial in devs:
        model = adb_model(adb, serial)
        if label and label.lower() in model.lower():
            target = (serial, model)
            break
    if target is None:
        if len(devs) == 1:
            target = (devs[0], adb_model(adb, devs[0]))
            warn(f"按唯一设备匹配：{target[1]}")
        else:
            bad(f"有 {len(devs)} 台 ADB 设备，无法确定哪台是 {label}：{devs}")
            return False

    serial, model = target
    info(f"    ADB 设备 {serial} ({model})")
    if dry_run:
        dim("dry-run，跳过执行")
        return True
    good, detail = adb_ensure_via_tmux(adb, serial, model)
    dim(f"结果：{detail}")
    time.sleep(3)
    cli2, err2 = ssh_connect(host)
    if cli2:
        good2, detail2 = check_context(cli2)
        cli2.close()
        if good2:
            ok(f"sshd 已就绪 · {detail2}")
            return True
        bad(f"SSH 通了但 {detail2}")
        return False
    bad(f"ADB 通道执行后仍连不上 SSH：{err2}")
    return False


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", action="append", default=[], help="指定 IP，可多次")
    ap.add_argument("--all", action="store_true", help="扫描网段 + 已登记设备")
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--skip-scan", action="store_true", help="不扫网段")
    args = ap.parse_args()

    if not os.path.isfile(ENSURE_SH):
        bad(f"找不到 {ENSURE_SH}")
        return 2

    targets = []
    for h in args.host:
        targets.append((h, ""))
    if args.all or not targets:
        for host, model in known_devices():
            if host not in [t[0] for t in targets]:
                targets.append((host, model))
        if not args.skip_scan:
            for host in scan_subnet():
                if host not in [t[0] for t in targets]:
                    targets.append((host, ""))

    if not targets:
        warn("没找到任何手机。先确认手机已连上 Wi-Fi 且 Termux 里跑过 setup_phone.sh。")
        return 1

    adb = find_adb()
    info(f"目标手机 {len(targets)} 台；ADB：{adb or '未找到'}")
    for host, model in targets:
        info(f"  - {host} {model}")

    results = []
    for host, model in targets:
        try:
            results.append((host, ensure_one(host, model, adb, args.dry_run)))
        except Exception as exc:
            bad(f"{host} 异常：{exc}")
            results.append((host, False))

    info("\n=== 汇总 ===")
    for host, good in results:
        (ok if good else bad)(f"{host} {'就绪' if good else '未就绪'}")
    return 0 if all(g for _, g in results) else 1


if __name__ == "__main__":
    sys.exit(main())
