#!/system/bin/sh
# batt_spoof service.sh — 兜底重试 + 启动动态 uevent 刷新守护
# 优化：不再固定先 sleep 20。
#   1) service 阶段开始时若已全部挂载（post-fs-data 成功），立即刷新隐藏并启动守护；
#   2) 若未挂载，先立即重试一次 post-fs-data.sh，仍失败才最多再等 5 轮（每轮 20s）；
#   3) 挂载齐备后，若 ENABLE_STD_UEVENT=1，启动 uevent_daemon.sh（幂等，不重复启动）。
case "$0" in
  */*) MODDIR=$(cd "${0%/*}" 2>/dev/null && pwd) || exit 1 ;;
  *)   MODDIR=$(pwd) ;;
esac
# shellcheck disable=SC1091
. "$MODDIR/config.sh"

# 默认不启用：什么都不做
if [ "$ENABLED" != "1" ]; then
  exit 0
fi

LOG="$MODDIR/mount.log"
trim_log "$LOG"
log() { echo "$(date '+%F %T') [service] $*" >> "$LOG"; }

all_mounted() {
  ok=1
  while IFS='|' read -r _name dst _mode _owner; do
    [ -n "$dst" ] || continue
    if ! is_mounted "$dst"; then
      ok=0
      break
    fi
  done <<EOF
$(target_specs)
EOF
  return $((1 - ok))
}

if all_mounted; then
  log "all targets already mounted; skip retry"
else
  log "not all targets mounted; retry post-fs-data now"
  sh "$MODDIR/post-fs-data.sh"
  i=0
  while [ $i -lt 5 ] && ! all_mounted; do
    sleep 20
    sh "$MODDIR/post-fs-data.sh"
    i=$((i+1))
  done
  if ! all_mounted; then
    log "WARNING: not all targets mounted after retries"
  fi
fi

# 刷新挂载隐藏列表（幂等；覆盖 post-fs-data 之后才补挂成功的场景）
if [ "$ENABLE_MOUNT_HIDE" = "1" ]; then
  if apply_mount_hide "$MODDIR"; then
    log "mount hide refreshed"
  else
    log "mount hide unavailable (ksud not found)"
  fi
fi

# 启用后统一启动守护进程：负责动态剩余容量/循环/深放/uevent、静态文件自恢复、历史数据改写
pidfile="$MODDIR/daemon.pid"
if [ -f "$pidfile" ]; then
  pid=$(cat "$pidfile" 2>/dev/null)
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    exit 0
  fi
  rm -f "$pidfile"
fi
setsid /system/bin/sh "$MODDIR/uevent_daemon.sh" </dev/null >/dev/null 2>&1 &
# 等待守护进程完成 cgroup 迁出与私有命名空间初始化并写出 pidfile（最多约 2.5s）
j=0
while [ $j -lt 25 ]; do
  if [ -f "$pidfile" ]; then
    pid=$(cat "$pidfile" 2>/dev/null)
    [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && break
  fi
  sleep 0.1 2>/dev/null || sleep 1
  j=$((j+1))
done
exit 0
