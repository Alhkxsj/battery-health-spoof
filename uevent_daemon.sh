#!/system/bin/sh
# batt_spoof uevent_daemon.sh — 运行期动态刷新与自恢复守护
#   1) 动态重建 power_supply/battery/uevent（仅替换 CHARGE_FULL 及可选的 CYCLE_COUNT / CHARGE_COUNTER / ENERGY_FULL）
#   2) 动态更新 battery_rm 与 charge_counter（按真实 chip_soc/capacity 与目标满充容量计算，仅变化时写盘）
#   3) 自恢复被系统服务改写的 system 可写静态假文件（battery_ui_soh / bcc_parms / ...）
#   4) 周期调用 history.sh 修正电池日志 CSV 与健康历史 JSON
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

trim_log "$LOG"
log() { echo "$(date '+%F %T') [daemon] $*" >> "$LOG"; }

# 默认不启用时不运行
if [ "$ENABLED" != "1" ]; then
  exit 0
fi

# shellcheck disable=SC1091
. "$MODDIR/history.sh"

echo $$ > "$PIDFILE"
trap 'rm -f "$PIDFILE"; exit 0' TERM INT

_read_line "$BATT/design_capacity"
case "$_v" in ''|*[!0-9]*|0) DESIGN=6700 ;; *) DESIGN="$_v" ;; esac
FCC=$(( (DESIGN * TARGET_HEALTH_PCT + 50) / 100 ))
QMAX2=$(( FCC - FCC / 2 ))
EF_OVERRIDE=""
if [ "$ENABLE_STD_CHARGE_FULL" = "1" ] && [ -r "$PSY/energy_full" ]; then
  _read_line "$PSY/energy_full"
  case "$_v" in ''|*[!0-9]*|0) ;; *) EF_OVERRIDE="$QMAX2" ;; esac
fi

# 运行期需要自恢复的 system 可写静态假文件列表（uevent / battery_rm / charge_counter 单独动态处理）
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
cur_rm=""
if [ "$ENABLE_DYNAMIC_RM" = "1" ]; then
  cur_rm=$($INIT_NS cat "$FAKE/battery_rm" 2>/dev/null)
fi
log "started pid=$$ interval=${INTERVAL}s fcc=$FCC cycle=${FAKE_CYCLE:-real} dyn_rm=$ENABLE_DYNAMIC_RM ef=${EF_OVERRIDE:-real} static=[${STATIC_FILES# }] history=$ENABLE_HISTORY_SPOOF"

while true; do
  # 关闭模块或挂载被 cleanup/外部卸载后自动退出
  if [ "$ENABLED" != "1" ] || ! is_mounted "$BATT/battery_fcc"; then
    log "disabled or core mount gone; exit"
    break
  fi

  # 1) 动态剩余容量：仅在计算值变化时写盘
  rm_arg=""
  if [ "$ENABLE_DYNAMIC_RM" = "1" ]; then
    new_rm=$(calc_rm "$FCC")
    rm_arg="$new_rm"
    if [ "$new_rm" != "$cur_rm" ]; then
      rm_ok=1
      if [ -r "$BATT/battery_rm" ]; then
        if printf '%s\n' "$new_rm" > "$STAGE/battery_rm" 2>>"$LOG" &&
           $INIT_NS cp "$STAGE/battery_rm" "$FAKE/battery_rm" 2>>"$LOG"; then
          chmod 644 "$STAGE/battery_rm" 2>/dev/null
          $INIT_NS chmod 444 "$FAKE/battery_rm" 2>/dev/null
          $INIT_NS chown 0:0 "$FAKE/battery_rm" 2>/dev/null
        else
          rm_ok=0
          log "battery_rm sync FAILED"
        fi
      fi
      if [ -r "$PSY/charge_counter" ]; then
        if printf '%s\n' "$((new_rm * 1000))" > "$STAGE/charge_counter" 2>>"$LOG" &&
           $INIT_NS cp "$STAGE/charge_counter" "$FAKE/charge_counter" 2>>"$LOG"; then
          chmod 644 "$STAGE/charge_counter" 2>/dev/null
          $INIT_NS chmod 444 "$FAKE/charge_counter" 2>/dev/null
          $INIT_NS chown 0:0 "$FAKE/charge_counter" 2>/dev/null
        else
          rm_ok=0
          log "charge_counter sync FAILED"
        fi
      fi
      [ "$rm_ok" = "1" ] && cur_rm="$new_rm"
    fi
  fi

  # 2) 动态 uevent：仅在内容变化时写盘
  if [ "$ENABLE_STD_UEVENT" = "1" ]; then
    new=$(build_uevent "$FCC" "$rm_arg" "$EF_OVERRIDE" 2>>"$LOG")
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

  # 3) 静态假文件自恢复（仅 system 属主文件可能被系统服务写入）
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

  # 4) 历史数据改写（电池日志 CSV / 电池健康历史 JSON）
  if [ "$ENABLE_HISTORY_SPOOF" = "1" ]; then
    history_scan
  fi

  sleep "$INTERVAL"
done

rm -f "$PIDFILE"
exit 0
