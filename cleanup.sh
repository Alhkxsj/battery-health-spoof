#!/system/bin/sh
# batt_spoof cleanup.sh — 立即撤销全部显示层挂载（不删除模块文件）
# 用法：su -c 'sh /data/adb/modules/batt_spoof/cleanup.sh'
# 注意：这里只停掉挂载/守护进程；已经改写过的历史日志和健康记录不会还原。
case "$0" in
  */*) MODDIR=$(cd "${0%/*}" 2>/dev/null && pwd) || exit 1 ;;
  *)   MODDIR=$(pwd) ;;
esac
# shellcheck disable=SC1091
. "$MODDIR/config.sh"

FAKE="$MODDIR/fake"
INIT_NS="nsenter -t 1 -m --"
PIDFILE="$MODDIR/daemon.pid"

# 先停掉 uevent 守护，避免卸载过程中继续写 fake 文件
if [ -f "$PIDFILE" ]; then
  pid=$(cat "$PIDFILE" 2>/dev/null)
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    kill "$pid" 2>/dev/null && echo "killed uevent daemon pid=$pid" || echo "kill FAILED pid=$pid"
    # 守护进程可能正在 sleep(3) 或首次改写历史文件，等它退出（最多约 15 秒），超时则强杀
    n=0
    while [ $n -lt 75 ] && kill -0 "$pid" 2>/dev/null; do
      sleep 0.2 2>/dev/null || sleep 1
      n=$((n+1))
    done
    if kill -0 "$pid" 2>/dev/null; then
      kill -9 "$pid" 2>/dev/null && echo "force killed uevent daemon pid=$pid" || true
    fi
  fi
  rm -f "$PIDFILE"
fi

# 清掉 KernelSU kernel umount 列表中的本模块条目（不依赖当前 ENABLE_MOUNT_HIDE 开关）
if remove_mount_hide "$MODDIR"; then
  echo "cleared kernel umount entries"
else
  echo "skip kernel umount cleanup (ksud not found)"
fi

all_target_dsts | while IFS= read -r dst; do
  [ -n "$dst" ] || continue
  if is_mounted "$dst"; then
    $INIT_NS umount "$dst" 2>/dev/null && echo "umounted $dst" || echo "umount FAILED $dst"
  else
    echo "skip $dst (not mounted)"
  fi
done

if awk -v d="$FAKE" '$5==d{f=1} END{exit !f}' /proc/1/mountinfo; then
  $INIT_NS umount "$FAKE" 2>/dev/null && echo "umounted tmpfs $FAKE" || echo "umount FAILED tmpfs $FAKE"
else
  echo "skip tmpfs $FAKE (not mounted)"
fi
rmdir "$MODDIR/.rsys" 2>/dev/null || true
