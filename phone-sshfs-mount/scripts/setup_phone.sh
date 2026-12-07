#!/data/data/com.termux/files/usr/bin/bash
# ==========================================================================
#  Phone Node · 手机端一键部署脚本 (setup_phone.sh)
#
#  在手机 Termux 里运行一次，完成：
#    1. 安装 openssh（若未装）
#    2. 生成 SSH 主机密钥（首次）
#    3. 写入公钥到 authorized_keys（免密登录）
#    4. 配置 sshd：监听 0.0.0.0、允许密钥认证、启用 sftp 子系统
#    5. 部署 Termux:Boot 自启保活脚本（sshd 挂了自动拉起）
#    6. 生成设备身份文件 ~/.phone-id（供电脑端识别设备、绑定盘符）
#    7. 申请存储权限（termux-setup-storage）
#
#  用法（在手机 Termux 里）：
#      bash setup_phone.sh
#      bash setup_phone.sh --pubkey "ssh-ed25519 AAAA... 电脑名"
#
#  脚本本身不含任何密钥，公钥必须由参数传入或由用户在提示中粘贴。
# ==========================================================================

set -u

PREFIX="${PREFIX:-/data/data/com.termux/files/usr}"
export PATH="$PREFIX/bin:$PATH"
export HOME="${HOME:-$PREFIX/home}"
export TMPDIR="$PREFIX/tmp"

LOG="$HOME/phone_setup.log"
PUBKEY_ARG=""
PUBKEY_FILE="$HOME/.ssh/id_ed25519.pub"
SCRIPT_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd)"
ENSURE_SH="$SCRIPT_DIR/ensure_sshd.sh"

# Termux 上 `pgrep -x sshd` / `pkill -x sshd` 完全无效（进程名带完整路径，
# -x 精确匹配匹配不上）。必须按完整路径匹配。
sshd_alive() { pgrep -f "$PREFIX/bin/sshd" >/dev/null 2>&1; }
sshd_kill()  { pkill -f "$PREFIX/bin/sshd" 2>/dev/null; }
port_up()    { (exec 3<>/dev/tcp/127.0.0.1/8022) >/dev/null 2>&1; }

log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOG"
}

die() {
  echo ""
  echo "!! $*"
  echo ""
  exit 1
}

# ---------------------------------------------------------------- 参数解析
while [ $# -gt 0 ]; do
  case "$1" in
    --pubkey) PUBKEY_ARG="${2:-}"; shift 2 ;;
    --pubkey-file) PUBKEY_FILE="${2:-}"; shift 2 ;;
    -h|--help)
      sed -n '2,25p' "$0"
      exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
done

echo "=============================================="
echo " Phone Node - 手机端部署"
echo "=============================================="
log "setup started"

# ---------------------------------------------------------------- 1. openssh
if ! command -v sshd >/dev/null 2>&1; then
  log "installing openssh ..."
  pkg install -y openssh >/dev/null 2>&1 || die "pkg install openssh failed"
fi
command -v sshd >/dev/null 2>&1 || die "sshd not found after install"
log "openssh OK"

# ---------------------------------------------------------------- 2. host key
HOSTKEY="$PREFIX/etc/ssh/ssh_host_ed25519_key"
if [ ! -f "$HOSTKEY" ]; then
  log "generating host key ..."
  ssh-keygen -t ed25519 -f "$HOSTKEY" -N "" >/dev/null 2>&1 || die "host keygen failed"
fi
chmod 600 "$HOSTKEY" 2>/dev/null
log "host key OK"

# ---------------------------------------------------------------- 3. 公钥
mkdir -p "$HOME/.ssh"
chmod 700 "$HOME/.ssh"

if [ -n "$PUBKEY_ARG" ]; then
  printf '%s\n' "$PUBKEY_ARG" >> "$HOME/.ssh/authorized_keys"
  log "public key appended from --pubkey"
elif [ -f "$PUBKEY_FILE" ]; then
  cp "$PUBKEY_FILE" "$HOME/.ssh/authorized_keys"
  log "public key copied from $PUBKEY_FILE"
else
  echo ""
  echo "需要把电脑的 SSH 公钥交给手机。"
  echo ""
  echo "  电脑端执行：  type %USERPROFILE%\\.ssh\\id_ed25519.pub"
  echo "  然后把整行内容粘贴到下面（以 ssh- 或 ecdsa- 开头）："
  echo ""
  printf "公钥> "
  read -r pasted || true
  if [ -z "${pasted:-}" ]; then
    die "no public key given"
  fi
  printf '%s\n' "$pasted" >> "$HOME/.ssh/authorized_keys"
fi

# 去重
if command -v awk >/dev/null 2>&1; then
  awk '!seen[$0]++' "$HOME/.ssh/authorized_keys" > "$HOME/.ssh/authorized_keys.tmp" \
    && mv "$HOME/.ssh/authorized_keys.tmp" "$HOME/.ssh/authorized_keys"
fi
chmod 600 "$HOME/.ssh/authorized_keys"
log "authorized_keys OK ($(wc -l < "$HOME/.ssh/authorized_keys") line(s))"

# ---------------------------------------------------------------- 4. sshd 配置
CFG="$PREFIX/etc/ssh/sshd_config"
mkdir -p "$PREFIX/etc/ssh"

if [ ! -f "$CFG" ]; then
  cat > "$CFG" <<'EOF'
Port 8022
AddressFamily any
ListenAddress 0.0.0.0

PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
AuthorizedKeysFile .ssh/authorized_keys

AllowUsers *
Subsystem sftp internal-sftp

UsePrivilegeSeparation no
PrintMotd no
AcceptEnv LANG LC_*
EOF
  log "sshd_config created"
else
  # 增量修正已有配置，不整份覆盖用户自定义项
  # 注意：每项必须是「关键字 参数」成对的一整行。
  # 早期版本用空格把所有项拼成一个字符串再 for 循环拆分，
  # 结果每行只写入第一个词（Port / ListenAddress / ...），
  # 其余词变成 sshd 的「no argument after keyword」而使 sshd 无法启动。
  need_add=""
  grep -q '^Port 8022'             "$CFG" || need_add="$need_add
Port 8022"
  grep -q '^ListenAddress 0.0.0.0' "$CFG" || need_add="$need_add
ListenAddress 0.0.0.0"
  grep -q '^PubkeyAuthentication yes' "$CFG" || need_add="$need_add
PubkeyAuthentication yes"
  grep -q '^Subsystem sftp'        "$CFG" || need_add="$need_add
Subsystem sftp internal-sftp"
  if [ -n "$need_add" ]; then
    # need_add 以换行开头，每个配置项独占一行
    printf '%s\n' "$need_add" | sed '/^$/d' >> "$CFG"
    log "sshd_config patched:$(printf '%s' "$need_add" | tr '\n' ';')"
  fi
fi

# ---------------------------------------------------------------- 5. 自启保活
# 看门狗的正文与「确保 sshd 活着」的实现放在 ensure_sshd.sh 里，只有那一份。
# setup_phone.sh 与 ensure_sshd.sh 一起分发，优先调用它，避免两份实现漂移。
BOOT_DIR="$HOME/.termux/boot"
mkdir -p "$BOOT_DIR"

if [ -f "$ENSURE_SH" ]; then
  cp "$ENSURE_SH" "$BOOT_DIR/ensure-sshd"
  chmod 700 "$BOOT_DIR/ensure-sshd"
  log "ensure_sshd.sh installed at ~/.termux/boot/ensure-sshd"
else
  # 兜底：ensure_sshd.sh 不在身边的最小看门狗（只负责拉起 sshd）
  cat > "$BOOT_DIR/start-sshd" <<'EOF'
#!/data/data/com.termux/files/usr/bin/bash
export PREFIX=/data/data/com.termux/files/usr
export PATH=$PREFIX/bin:$PATH
export HOME=/data/data/com.termux/files/home
port_up() { (exec 3<>/dev/tcp/127.0.0.1/8022) >/dev/null 2>&1; }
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
if ! port_up; then
  pkill -f "$PREFIX/bin/sshd" 2>/dev/null
  sleep 1
  $PREFIX/bin/sshd
  echo "[$(date)] sshd started rc=$?" >> "$HOME/sshd.log"
fi
termux-wake-lock 2>/dev/null
while true; do
  sleep 15
  termux-wake-lock 2>/dev/null
  if ! port_up && ! sshd_alive; then
    pkill -f "$PREFIX/bin/sshd" 2>/dev/null
    sleep 1
    $PREFIX/bin/sshd
    echo "[$(date)] sshd revived" >> "$HOME/sshd.log"
  fi
done
EOF
  chmod 700 "$BOOT_DIR/start-sshd"
  log "fallback boot keeper installed at ~/.termux/boot/start-sshd"
fi

# ---------------------------------------------------------------- 6. 设备身份
# 电脑端用它识别"这台手机是谁"，从而在 IP 变化后仍认回同一个盘符。
# 关键字段：
#   user   Termux 的 Linux 用户名（u0_aXXX，每台机不同）
#   model  机型
#   id     稳定的随机设备 ID（写入后不再变）
#   fp     SSH host key 指纹（重装系统才会变）
IDFILE="$HOME/.phone-id"
if [ ! -f "$IDFILE" ]; then
  RAND_ID="$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  MODEL="$(getprop ro.product.model 2>/dev/null | tr -d '\r\n')"
  [ -z "$MODEL" ] && MODEL="Android"
  USER_NAME="$(id -un 2>/dev/null | tr -d '\r\n')"
  FP="$(ssh-keygen -lf "$HOSTKEY.pub" 2>/dev/null | awk '{print $2}')"
  cat > "$IDFILE" <<EOF
user=$USER_NAME
model=$MODEL
id=$RAND_ID
fp=$FP
port=8022
EOF
  chmod 600 "$IDFILE"
  log "device identity created"
else
  log "device identity already exists (kept)"
fi

# ---------------------------------------------------------------- 7. 启动 sshd
# 关键：用 setsid 让看门狗脱离当前会话常驻，否则 adb/SSH 会话一结束，
# sshd 就跟着死，手机失联且无人拉回。
if [ -f "$ENSURE_SH" ]; then
  bash "$ENSURE_SH" --restart 2>&1 | tee -a "$LOG"
  if port_up; then
    log "sshd running (via ensure_sshd.sh)"
  else
    log "WARNING: sshd not listening after ensure_sshd.sh"
  fi
else
  sshd_kill
  sleep 1
  "$PREFIX/bin/sshd" 2>>"$LOG" || log "WARNING: sshd failed to start"
  sleep 2
  if port_up; then
    log "sshd running"
  else
    log "WARNING: sshd did not start"
  fi
fi

# ---- 上下文自检 ----
# sshd 必须在 Termux 应用自身上下文（untrusted_app）里启动。
# 如果 setup 是通过 `adb shell run-as com.termux` 跑的，sshd 会落在
# runas_app 域，/storage/emulated/0 权限被拒 -> 挂载出来是空盘。
CTX="$(id -Z 2>/dev/null)"
case "$CTX" in
  *runas_app*)
    echo ""
    echo "[!] 警告：当前处于 runas_app 上下文（多半是 adb shell run-as 启动的）"
    echo "    这样启动的 sshd 访问不了 /storage/emulated/0（Permission denied），"
    echo "    挂载后会是个空盘。请改用以下任一方式："
    echo "      A. 在手机 Termux 里直接运行本脚本（上下文正确）"
    echo "      B. 电脑上执行 PhoneMount.ps1 ensure（会自动用 tmux 通道在正确上下文重启）"
    echo "    当前上下文：$CTX"
    echo ""
    log "WARNING: wrong SELinux context ($CTX) - storage will be inaccessible"
    ;;
esac

# ---------------------------------------------------------------- 8. 存储权限
echo ""
echo "----------------------------------------------"
if [ -L "$HOME/storage/shared" ] || [ -d "$HOME/storage/shared" ]; then
  echo "[OK] storage already granted: ~/storage/shared"
else
  echo "Granting storage access ..."
  echo "  a system dialog will appear - tap ALLOW."
  termux-setup-storage 2>/dev/null || true
  sleep 3
  if [ -d "$HOME/storage/shared" ]; then
    echo "[OK] storage granted"
  else
    echo "[!] storage NOT granted."
    echo "    Run 'termux-setup-storage' manually in Termux and tap ALLOW."
    echo "    Without it the phone storage cannot be mounted as a drive."
  fi
fi

# ---------------------------------------------------------------- 9. 定时唤醒
# MIUI 会冻结后台应用：Termux 进程整个被挂起时，watchdog 循环也会停。
# 用 Android JobScheduler 定时拉起 Termux（哪怕被杀也会被系统唤醒）。
# 每 15 分钟一次，代价极小但能显著提升存活率。
if command -v termux-job-scheduler >/dev/null 2>&1 && pm list packages 2>/dev/null | grep -q 'com.termux.api'; then
  cat > "$HOME/.termux/boot/job-scheduler.sh" <<'JOBEOF'
#!/data/data/com.termux/files/usr/bin/bash
# 由 JobScheduler 调起：确保 sshd 活着，并唤醒 Termux 自身
export PREFIX=/data/data/com.termux/files/usr
export PATH=$PREFIX/bin:$PREFIX/bin:/system/bin
export HOME=/data/data/com.termux/files/home
port_up() { (exec 3<>/dev/tcp/127.0.0.1/8022) >/dev/null 2>&1; }
if ! port_up; then
  $PREFIX/bin/sshd
  echo "[$(date)] sshd revived by job-scheduler" >> "$HOME/sshd.log"
fi
JOBEOF
  chmod 700 "$HOME/.termux/boot/job-scheduler.sh"

  # 用 termux-job-scheduler 注册周期任务（周期 15 分钟，最小 900000 ms）
  #
  # 关键：必须加 timeout。
  # termux-job-scheduler 依赖 com.termux.api 的 IPC 通道；api 没装时
  # 进程会**无限阻塞**而不是报错退出，实测能把 setup 脚本整个卡死在这里。
  # 同样地，注册前先确认 com.termux.api 已安装。
  TS=$(timeout 15 termux-job-scheduler --period 900000 --script "$HOME/.termux/boot/job-scheduler.sh" 2>&1 | tr -dc '0-9')
  if [ -n "$TS" ]; then
    log "job scheduler registered (task $TS, every 15 min)"
  else
    log "job scheduler registration failed (non-fatal)"
  fi
else
  log "termux-job-scheduler unavailable or com.termux.api missing - skipped (watchdog still active)"
fi

# ---------------------------------------------------------------- 完成
IP=$(ip -4 addr show wlan0 2>/dev/null | grep -o 'inet [0-9.]*' | cut -d' ' -f2 | head -1)
[ -z "$IP" ] && IP=$(hostname -I 2>/dev/null | awk '{print $1}')

echo ""
echo "=============================================="
echo " DONE - phone node is ready"
echo "=============================================="
echo " SSH address : ${USER_NAME:-u0_aXXX}@${IP:-<ip>}:8022"
echo " identity    : $IDFILE"
cat "$IDFILE" | sed 's/^/   /'
echo ""
echo " Next: on the PC run the mount script."
echo "=============================================="
log "setup finished"
