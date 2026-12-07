#!/data/data/com.termux/files/usr/bin/bash
# ==========================================================================
#  ensure_sshd.sh - 手机端「确保 SSH 可用」幂等脚本
#
#  解决的问题：
#    1. sshd 随 adb / SSH 会话结束被杀 -> 手机失联，且无人拉回。
#       解法：看门狗用 setsid 脱离会话常驻。
#    2. sshd 若是在错误的 SELinux 上下文里启动（例如用
#       `adb shell run-as` 拉起，落在 runas_app 域），
#       /storage/emulated/0 会 Permission denied，挂载出来是空盘。
#       解法：必须在 Termux 应用自身上下文（untrusted_app）里启动，
#       见 references/troubleshooting.md 的「上下文」一节。
#
#  做四件事，全部幂等，可反复执行：
#    1. 校验 / 修复 sshd_config（配置坏了自动重建，绝不把多项拼成一行）
#    2. 部署保活看门狗 ~/.termux/boot/start-sshd
#    3. 用 setsid 让看门狗脱离当前会话常驻，并确保 sshd 已启动
#    4. 自检：127.0.0.1:8022 是否真的在监听
#
#  投递方式（三选一，效果相同）：
#    SSH : cat ensure_sshd.sh | ssh -p 8022 <user>@<ip> 'bash -s'
#    ADB : adb shell "run-as com.termux bash -s" < ensure_sshd.sh
#    手跑: bash ensure_sshd.sh
#
#  参数：
#    --restart   强制杀掉现有 sshd 与看门狗后重启。
#                用途：sshd 是在错误的 SELinux 上下文里起的，必须换上下文重启。
#
#  结果：最后一行输出 "ENSURE_RESULT: ..."，同时写入
#        $HOME/.phone_mount_ensure_result.txt（tmux 方式执行时 stdout 不可见）
#
#  退出码：0 = sshd 已就绪；1 = 失败（详情见 stderr 与 $HOME/sshd.log）
# ==========================================================================
set -u

PREFIX="${PREFIX:-/data/data/com.termux/files/usr}"
HOME_DIR="${TERMUX_HOME:-/data/data/com.termux/files/home}"
export PREFIX HOME_DIR
export PATH="$PREFIX/bin:$PATH"
export TMPDIR="$PREFIX/tmp"

LOG="$HOME_DIR/sshd.log"
RESULT_FILE="$HOME_DIR/.phone_mount_ensure_result.txt"
BOOT_DIR="$HOME_DIR/.termux/boot"
CFG="$PREFIX/etc/ssh/sshd_config"
WATCHDOG="$BOOT_DIR/start-sshd"

FORCE_RESTART=0
for a in "$@"; do
  case "$a" in
    --restart) FORCE_RESTART=1 ;;
    -h|--help) sed -n '2,35p' "$0"; exit 0 ;;
  esac
done

mkdir -p "$BOOT_DIR" "$PREFIX/etc/ssh" 2>/dev/null || true

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "$LOG" 2>/dev/null || true; }
say() { echo "$*"; }

# ---------------------------------------------------------------- 存活判定
# 端口是否真的在监听。用 bash 的 /dev/tcp，不依赖 ss/netstat
# （在 run-as 上下文里 ss 看不到别的进程占用的 socket）。
port_up() { (exec 3<>/dev/tcp/127.0.0.1/8022) >/dev/null 2>&1; }

# sshd 进程是否存在。
#
# 踩过的坑：Termux 上 `pgrep -x sshd` / `pkill -x sshd` 完全无效——
# 进程的 comm 带完整路径，-x 精确匹配反而匹配不上。曾经因此让看门狗
# 每 15 秒都误判「sshd 挂了」并反复尝试重启，日志被刷满。
#
# 而且不同启动方式下 argv[0] 还不同：
#   - 直接启动   -> /data/.../usr/bin/sshd
#   - runsv 托管 -> sshd            （termux-services / runit）
# 所以按固定字符串匹配也不可靠。这里逐个读 /proc/<pid>/cmdline 判断，
# 并排除：会话进程 sshd-session、监管进程 runsv/svlogd、看门狗自身。
sshd_alive() {
  local p cmd
  for p in $(pgrep -f sshd 2>/dev/null); do
    [ "$p" = "$$" ] && continue
    cmd=$(tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null)
    case "$cmd" in
      *sshd-session*|*runsv*|*svlogd*|*start-sshd*|*ensure-sshd*|*ensure_sshd*) continue ;;
      *sshd*) return 0 ;;
    esac
  done
  return 1
}

# 只杀「我们自己起的」sshd（cmdline 是完整路径 $PREFIX/bin/sshd）。
# 由 runsv / termux-services 托管的 sshd（argv[0] 就是 "sshd"）一律不碰 ——
# 那是监管进程管的，杀了它监管进程会立刻再拉一个，
# 而新起的那个可能落在不同的 SELinux 上下文里，存储访问会间歇性失效。
sshd_kill() {
  local p cmd
  for p in $(pgrep -f sshd 2>/dev/null); do
    [ "$p" = "$$" ] && continue
    cmd=$(tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null)
    case "$cmd" in
      *sshd-session*|*runsv*|*svlogd*|*start-sshd*|*ensure-sshd*|*ensure_sshd*) continue ;;
      */bin/sshd) kill "$p" 2>/dev/null ;;
    esac
  done
}

# ---------------------------------------------------------------- 1. sshd_config
write_template_config() {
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
Subsystem sftp /data/data/com.termux/files/usr/libexec/sftp-server

UsePrivilegeSeparation no
PrintMotd no
AcceptEnv LANG LC_*
EOF
}

ensure_config() {
  if [ ! -f "$CFG" ]; then
    write_template_config
    log "sshd_config created"
    return 0
  fi

  # `sshd -t` 是唯一可靠的判据。
  # 历史踩坑：早期版本把多项配置拼成一个空格分隔的字符串，再按空格切分
  # 逐行写入，结果每行只剩关键字、参数全丢（"no argument after keyword"），
  # sshd 直接起不来。检测到配置不可用时一律重建，不去猜用户改了什么。
  if ! "$PREFIX/bin/sshd" -t -f "$CFG" >/dev/null 2>&1; then
    say "[!] sshd_config invalid - rebuilding"
    log "sshd_config invalid, rebuilding"
    cp "$CFG" "$CFG.bak.$(date +%s)" 2>/dev/null || true
    write_template_config
  else
    # 配置可用，只补齐缺失项。
    # 关键：每项必须是「关键字 参数」成对的一整行，逐行追加，绝不拼接。
    local pair key
    for pair in "Port 8022" \
                "ListenAddress 0.0.0.0" \
                "PubkeyAuthentication yes" \
                "PasswordAuthentication no" \
                "AuthorizedKeysFile .ssh/authorized_keys" \
                "Subsystem sftp $PREFIX/libexec/sftp-server"; do
      key="${pair%% *}"
      if ! grep -q "^${key}[[:space:]]" "$CFG"; then
        printf '%s\n' "$pair" >> "$CFG"
        log "sshd_config += $pair"
      fi
    done
    # 补完再验一次；万一补坏了也走重建
    if ! "$PREFIX/bin/sshd" -t -f "$CFG" >/dev/null 2>&1; then
      say "[!] patched config still invalid - rebuilding"
      log "patched config invalid, rebuilding"
      cp "$CFG" "$CFG.bak.$(date +%s)" 2>/dev/null || true
      write_template_config
    fi
  fi

  if "$PREFIX/bin/sshd" -t -f "$CFG" >/dev/null 2>&1; then
    log "sshd_config OK"
    return 0
  fi
  say "[X] sshd_config cannot be fixed"
  log "sshd_config STILL BAD"
  return 1
}

# ---------------------------------------------------------------- 2. 看门狗
# 看门狗正文只有这一份（setup_phone.sh 也调用本脚本，二者不会漂移）。
install_watchdog() {
  cat > "$WATCHDOG" <<'EOF'
#!/data/data/com.termux/files/usr/bin/bash
# Termux:Boot 自启脚本 - 启动并保活 sshd
export PREFIX=/data/data/com.termux/files/usr
export PATH=$PREFIX/bin:$PREFIX/bin:/system/bin
export TMPDIR=$PREFIX/tmp
export HOME=/data/data/com.termux/files/home

mkdir -p "$HOME/.ssh"
chmod 700 "$HOME/.ssh" 2>/dev/null
chmod 600 "$HOME/.ssh/authorized_keys" 2>/dev/null

# 记录自身上下文：看门狗拉起的 sshd 会继承这个上下文。
# 一旦这里显示 runas_app，手机存储就读不了（挂载出来是空盘）。
echo "[$(date)] watchdog start ctx=$(id -Z 2>/dev/null)" >> "$HOME/sshd.log"

CFG=$PREFIX/etc/ssh/sshd_config
if [ -f "$CFG" ]; then
  grep -q '^ListenAddress 0.0.0.0' "$CFG" || echo "ListenAddress 0.0.0.0" >> "$CFG" 2>/dev/null
fi

port_up() { (exec 3<>/dev/tcp/127.0.0.1/8022) >/dev/null 2>&1; }
sshd_alive() {
  local p cmd
  for p in $(pgrep -f sshd 2>/dev/null); do
    [ "$p" = "$$" ] && continue
    cmd=$(tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null)
    case "$cmd" in
      *sshd-session*|*runsv*|*svlogd*|*start-sshd*|*ensure-sshd*|*ensure_sshd*) continue ;;
      *sshd*) return 0 ;;
    esac
  done
  return 1
}
# 只杀自己起的（完整路径）；runsv 托管的交给监管进程，别插手
sshd_kill() {
  local p cmd
  for p in $(pgrep -f sshd 2>/dev/null); do
    [ "$p" = "$$" ] && continue
    cmd=$(tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null)
    case "$cmd" in
      *sshd-session*|*runsv*|*svlogd*|*start-sshd*|*ensure-sshd*|*ensure_sshd*) continue ;;
      */bin/sshd) kill "$p" 2>/dev/null ;;
    esac
  done
}

# 端口不通才动手：
#   端口通 -> 一切正常，绝不碰（否则会掐断正在使用的 SSH 连接）
#   端口不通 + 进程没了 -> 立刻重启
#   端口不通 + 进程还在 -> 判定为半死不活，连续两轮后重启
if ! port_up; then
  sshd_kill
  sleep 1
  $PREFIX/bin/sshd
  echo "[$(date)] sshd started rc=$?" >> "$HOME/sshd.log"
fi

# ---- MIUI / 省电策略对抗 ----
termux-wake-lock 2>/dev/null
am set-inactive com.termux false >/dev/null 2>&1
settings put global low_power 0 >/dev/null 2>&1
dumpsys deviceidle whitelist +com.termux >/dev/null 2>&1

# ---- 保活主循环 ----
CHECK_INTERVAL=15
FAIL_STREAK=0
while true; do
  sleep $CHECK_INTERVAL
  termux-wake-lock 2>/dev/null

  if port_up; then
    FAIL_STREAK=0
    continue
  fi

  FAIL_STREAK=$((FAIL_STREAK + 1))
  if [ $FAIL_STREAK -ge 2 ] || ! sshd_alive; then
    echo "[$(date)] sshd down (streak=$FAIL_STREAK) - restarting" >> "$HOME/sshd.log"
    sshd_kill
    sleep 1
    $PREFIX/bin/sshd
    FAIL_STREAK=0
  fi
done
EOF
  chmod 700 "$WATCHDOG"
  log "watchdog installed at $WATCHDOG"
}

# ---------------------------------------------------------------- 3. 启动
start_watchdog() {
  # 关键：install_watchdog 刚把看门狗脚本文件覆盖过，
  # 但**正在跑的那个还是旧代码**。必须重启看门狗，
  # 否则「文件里是新逻辑、跑着的是旧逻辑」，行为与预期不符。
  # 实际踩过：旧版本用 `pgrep -x sshd` 恒不匹配，每 15 秒误判「sshd 挂了」
  # 反复重启；新起的 sshd 可能落在不同 SELinux 上下文，
  # 表现为 `id -Z` 间歇性报错、手机存储访问时好时坏。
  if pgrep -f "$WATCHDOG" >/dev/null 2>&1; then
    pkill -f "$WATCHDOG" 2>/dev/null
    sleep 1
    log "old watchdog stopped (restart with new code)"
  fi
  # setsid：新会话，父进程（adb shell / ssh）退出后不会被连带杀掉。
  # 这是「会话一断手机就失联」的根治点。
  setsid "$WATCHDOG" </dev/null >>"$LOG" 2>&1 &
  sleep 2
  if pgrep -f "$WATCHDOG" >/dev/null 2>&1; then
    log "watchdog launched (detached)"
    return 0
  fi
  say "[!] watchdog failed to launch"
  log "watchdog launch FAILED"
  return 1
}

ensure_sshd() {
  # 判据用「端口是否在监听」，而不是只看进程。
  if port_up; then
    log "sshd already listening"
    return 0
  fi
  if ! sshd_alive; then
    "$PREFIX/bin/sshd" 2>>"$LOG"
    sleep 2
  fi
  port_up
}

# 强制重启：杀掉旧 sshd 与旧看门狗。
# 必须同时杀看门狗，否则它会在 15 秒内把「旧上下文的 sshd」再拉起来。
kill_all() {
  sshd_kill
  pkill -f "$WATCHDOG" 2>/dev/null
  sleep 1
  log "killed existing sshd + watchdog (forced restart)"
}

# ---------------------------------------------------------------- 主流程
say "== ensure_sshd: $(date '+%Y-%m-%d %H:%M:%S') =="

ensure_config || { say "[X] sshd_config broken"; exit 1; }
install_watchdog

if [ "$FORCE_RESTART" = "1" ]; then
  kill_all
fi

start_watchdog
ensure_sshd || say "[X] sshd could not be started"

sleep 1
if port_up; then
  PORT_STATE="yes"
else
  PORT_STATE="no"
fi
WD_STATE="no"; pgrep -f "$WATCHDOG" >/dev/null 2>&1 && WD_STATE="yes"
SSHD_STATE="no"; sshd_alive && SSHD_STATE="yes"

SUMMARY="ENSURE_RESULT: sshd=$SSHD_STATE port=$PORT_STATE watchdog=$WD_STATE"
say "sshd=$SSHD_STATE port8022=$PORT_STATE watchdog=$WD_STATE"
say "$SUMMARY"
printf '%s\n' "$SUMMARY" > "$RESULT_FILE" 2>/dev/null || true

if [ "$PORT_STATE" = "yes" ]; then
  exit 0
fi
exit 1
