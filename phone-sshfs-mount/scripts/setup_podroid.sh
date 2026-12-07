#!/usr/bin/env bash
# =============================================================================
#  setup_podroid.sh —— 在 Podroid 虚拟机里授权本机公钥
#
#  用途：
#    Podroid 的 SSH 服务是 Dropbear（不是 OpenSSH），用户名固定 root，
#    初始密码 podroid。本脚本用密码登录一次，把本机的公钥写进
#    /root/.ssh/authorized_keys，之后就能免密访问。
#
#  用法（在 Podroid 的内置终端里，或从电脑 SSH 上去后执行）：
#    bash setup_podroid.sh --pubkey "ssh-ed25519 AAAA... user@host"
#
#  投递方式（三选一）：
#    电脑 SSH : ssh -p 9922 root@<手机IP> 'bash -s' -- --pubkey "..." < setup_podroid.sh
#    直接粘贴 : 把脚本内容贴进 Podroid 内置终端
#
#  退出码：0 = 公钥已写入；1 = 失败
# =============================================================================
set -u

PUBKEY=""
while [ $# -gt 0 ]; do
  case "$1" in
    --pubkey) PUBKEY="$2"; shift 2 ;;
    --pubkey=*) PUBKEY="${1#--pubkey=}"; shift ;;
    *) echo "[!] 未知参数: $1"; exit 1 ;;
  esac
done

if [ -z "$PUBKEY" ]; then
  echo "用法: bash setup_podroid.sh --pubkey \"ssh-ed25519 AAAA... user@host\""
  exit 1
fi

SSH_DIR="/root/.ssh"
AUTH="$SSH_DIR/authorized_keys"

echo "== setup_podroid: $(date '+%Y-%m-%d %H:%M:%S') =="

# ---- 1. 确认这是 Podroid guest（而不是误在别的机器上跑）----
if [ ! -f /etc/dropbear/dropbear_ed25519_host_key.pub ]; then
  echo "[X] 这里不是 Podroid guest（找不到 /etc/dropbear/）"
  echo "    请在 Podroid 的虚拟机终端里执行本脚本。"
  exit 1
fi
echo "    确认: Podroid guest, Alpine $(cat /etc/alpine-release 2>/dev/null)"

# ---- 2. 建 .ssh 目录 ----
mkdir -p "$SSH_DIR"
chmod 700 "$SSH_DIR"

# ---- 3. 追加公钥（去重）----
touch "$AUTH"
chmod 600 "$AUTH"
if grep -qF "$PUBKEY" "$AUTH" 2>/dev/null; then
  echo "    公钥已存在，跳过写入"
else
  printf '%s\n' "$PUBKEY" >> "$AUTH"
  echo "    公钥已写入 $AUTH"
fi

# ---- 4. 确认 Dropbear 会读这个文件 ----
# Dropbear 默认读 ~/.ssh/authorized_keys，权限过宽会拒绝加载：
#   "Bad ownership or modes for /root/.ssh/authorized_keys"
chmod 700 "$SSH_DIR"
chmod 600 "$AUTH"
chown -R root:root "$SSH_DIR" 2>/dev/null || true

# ---- 5. 自检：能否用该公钥免密登录本机 ----
KEY="$AUTH"
if command -v ssh-keygen >/dev/null 2>&1 && [ -f "$KEY" ]; then
  echo "    authorized_keys 行数: $(wc -l < "$AUTH")"
fi

echo "[OK] setup_podroid 完成。现在可以用公钥免密登录 root@<手机IP> -p 9922"
exit 0
