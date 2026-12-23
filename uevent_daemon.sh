#!/system/bin/sh
# batt_spoof uevent_daemon.sh — 动态重建被覆盖的 power_supply/battery/uevent
# 从真实节点读取实时状态/电量/电压/电流等，仅替换 CHARGE_FULL（以及 FAKE_CYCLE 时的 CYCLE_COUNT），
# 避免静态覆盖 uevent 导致 SOC/温度/电压等被冻结。
# 优化：
#   - 内容先在内存变量比较，仅变化时才写 stage + tmpfs（避免每 3s 无意义写 /data）；
#   - 顺带校验 system 可写的静态假文件（battery_ui_soh / bcc_parms / ...），
#     若被系统服务改写则从 stage 自动恢复。
case "$0" in
  */*) MODDIR=$(cd "${0%/*}" 2>/dev/null && pwd) || exit 1 ;;
  *)   MODDIR=$(pwd) ;;
esac
# shellcheck disable=SC1091
. "$MODDIR/config.sh"

FAKE="$MODDIR/fake"
STAGE="$MODDIR/stage"
LOG="$MODDIR/mount.log"
PIDFILE="$MODDIR/daemon.pid"
INIT_NS="nsenter -t 1 -m --"
INTERVAL=3

log() { echo "$(date '+%F %T') [daemon] $*" >> "$LOG"; }

# 默认不启用时不运行
if [ "$ENABLED" != "1" ]; then
  exit 0
fi

# shellcheck disable=SC1091
. "$MODDIR/history.sh"

echo $$ > "$PIDFILE"
trap 'rm -f "$PIDFILE"; exit 0' TERM INT

DESIGN=$(cat "$BATT/design_capacity" 2>/dev/null)
[ -z "$DESIGN" ] && DESIGN=6700
FCC=$(( (DESIGN * TARGET_HEALTH_PCT + 50) / 100 ))

# 运行期需要自恢复的 system 可写静态假文件列表（uevent 单独动态处理）
STATIC_FILES=""
while IFS='|' read -r name _dst _mode owner; do
  [ "$owner" = "system" ] || continue
  [ "$name" = "uevent" ] && continue
  STATIC_FILES="$STATIC_FILES $name"
done <<EOF
$(target_specs)
EOF

cur=""
if [ "$ENABLE_STD_UEVENT" = "1" ]; then
  cur=$($INIT_NS cat "$FAKE/uevent" 2>/dev/null)
fi
log "started pid=$$ interval=${INTERVAL}s fcc=$FCC cycle=${FAKE_CYCLE:-real} static=[${STATIC_FILES# }] history=$ENABLE_HISTORY_SPOOF"

while true; do
  # 关闭模块或挂载被 cleanup/外部卸载后自动退出
  if [ "$ENABLED" != "1" ] || ! is_mounted "$BATT/battery_fcc"; then
    log "disabled or core mount gone; exit"
    break
  fi

  # 1) 动态 uevent：仅在内容变化时写盘
  if [ "$ENABLE_STD_UEVENT" = "1" ]; then
    new=$(build_uevent "$FCC" 2>>"$LOG")
    if [ -n "$new" ] && [ "$new" != "$cur" ]; then
      if printf '%s\n' "$new" > "$STAGE/uevent" 2>>"$LOG" &&
         $INIT_NS cp "$STAGE/uevent" "$FAKE/uevent" 2>>"$LOG"; then
        chmod 644 "$STAGE/uevent" 2>/dev/null
        $INIT_NS chmod 644 "$FAKE/uevent" 2>/dev/null
        cur="$new"
      else
        log "uevent sync FAILED"
      fi
    fi
  fi

  # 2) 静态假文件自恢复（仅 system 属主文件可能被系统服务写入）
  for f in $STATIC_FILES; do
    [ -f "$STAGE/$f" ] || continue
    if ! $INIT_NS cmp -s "$STAGE/$f" "$FAKE/$f" 2>/dev/null; then
      if $INIT_NS cp "$STAGE/$f" "$FAKE/$f" 2>>"$LOG"; then
        $INIT_NS chmod 644 "$FAKE/$f" 2>/dev/null
        $INIT_NS chown 1000:1000 "$FAKE/$f" 2>/dev/null
        log "restored modified static file: $f"
      else
        log "restore static $f FAILED"
      fi
    fi
  done

  # 3) 历史数据改写（电池日志 CSV / 电池健康历史 JSON）
  if [ "$ENABLE_HISTORY_SPOOF" = "1" ]; then
    history_scan
  fi

  sleep "$INTERVAL"
done

rm -f "$PIDFILE"
exit 0
