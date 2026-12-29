#!/system/bin/sh
# batt_spoof uevent_daemon.sh — 周期刷新动态节点、跟踪真实充电/循环/深放增量、
#   自恢复被系统改写的静态假文件，并按需动态改写电池历史记录。
# 由 service.sh 通过 setsid 启动；可由 cleanup.sh 终止。
trap '' HUP PIPE

case "$0" in
  */*) MODDIR=$(cd "${0%/*}" 2>/dev/null && pwd) || exit 1 ;;
  *)   MODDIR=$(pwd) ;;
esac
# shellcheck disable=SC1091
. "$MODDIR/config.sh"

# 默认不启用时不运行
if [ "$ENABLED" != "1" ]; then
  exit 0
fi

# 迁出应用 cgroup，防止通过 WebUI 启动时在管理器关闭后被冻结/查杀
escape_cgroups

# 在独立 mount namespace 中挂载私有 sysfs，从而在全部覆盖挂载生效期间仍能实时读取真实内核节点
if [ "${BATT_SPOOF_PRIVATE_NS:-0}" != "1" ]; then
  _bb=$(find_busybox)
  if [ -n "$_bb" ] && command -v unshare >/dev/null 2>&1; then
    BATT_SPOOF_PRIVATE_NS=1
    export BATT_SPOOF_PRIVATE_NS
    exec unshare -m /system/bin/sh "$MODDIR/uevent_daemon.sh"
  fi
fi

FAKE="$MODDIR/fake"
STAGE="$MODDIR/stage"
LOG="$MODDIR/mount.log"
PIDFILE="$MODDIR/daemon.pid"
INIT_NS="nsenter -t 1 -m --"
INTERVAL=3

mkdir -p "$STAGE"
trim_log "$LOG"
log() { echo "$(date '+%F %T') [daemon] $*" >> "$LOG"; }

HAVE_RSYS=0
RSYS="$MODDIR/.rsys"
R_BATT="$BATT"
R_PSY="$PSY"
R_COMMON="$COMMON"
if [ "${BATT_SPOOF_PRIVATE_NS:-0}" = "1" ]; then
  _bb=$(find_busybox)
  if [ -n "$_bb" ] && "$_bb" mount --make-rprivate / 2>/dev/null; then
    mkdir -p "$RSYS" 2>/dev/null
    if mount -t sysfs sysfs "$RSYS" 2>/dev/null; then
      HAVE_RSYS=1
      R_BATT="$RSYS/class/oplus_chg/battery"
      R_PSY="$RSYS/class/power_supply/battery"
      R_COMMON="$RSYS/class/oplus_chg/common"
    fi
  fi
fi

# shellcheck disable=SC1091
. "$MODDIR/history.sh"

echo $$ > "$PIDFILE"
cleanup_exit() {
  [ "$HAVE_RSYS" = "1" ] && umount "$RSYS" 2>/dev/null || true
  rm -f "$PIDFILE"
  exit 0
}
trap cleanup_exit TERM INT

_read_line "$R_BATT/design_capacity"
case "$_v" in ''|*[!0-9]*|0) DESIGN=6700 ;; *) DESIGN="$_v" ;; esac
FCC=$(( (DESIGN * TARGET_HEALTH_PCT + 50) / 100 ))
QMAX1=$(( FCC / 2 ))
QMAX2=$(( FCC - QMAX1 ))
RAW_FCC=$(( FCC - 10 * TARGET_HEALTH_PCT ))
[ "$RAW_FCC" -lt 0 ] && RAW_FCC=0
EF_OVERRIDE=""
if [ "$ENABLE_STD_CHARGE_FULL" = "1" ] && [ -r "$R_PSY/energy_full" ]; then
  _read_line "$R_PSY/energy_full"
  case "$_v" in ''|*[!0-9]*|0) ;; *) EF_OVERRIDE="$QMAX2" ;; esac
fi

# 读取初始真实循环/深放值并确保基准已初始化
last_real_cycle=""
last_real_deep=""
if [ "$HAVE_RSYS" = "1" ] || ! is_mounted "$PSY/cycle_count"; then
  _read_line "$R_PSY/cycle_count"
  case "$_v" in ''|*[!0-9]*) ;; *) last_real_cycle="$_v" ;; esac
fi
if [ "$HAVE_RSYS" = "1" ] || ! is_mounted "$COMMON/deep_dischg_counts"; then
  _read_line "$R_COMMON/deep_dischg_counts"
  case "$_v" in ''|*[!0-9]*) ;; *) last_real_deep="$_v" ;; esac
fi
ensure_cycle_base "$MODDIR" "$last_real_cycle" "$last_real_deep"

# 运行期需要自恢复的 system 可写假文件列表（uevent / battery_rm / charge_counter 单独动态处理）
STATIC_FILES=""
while IFS='|' read -r name _dst _mode owner; do
  [ "$owner" = "system" ] || continue
  [ "$name" = "uevent" ] && continue
  STATIC_FILES="$STATIC_FILES $name"
done <<EOF
$(target_specs)
EOF

sync_fake() {
  _sf_name="$1"; _sf_mode="$2"; _sf_owner="$3"
  chmod 644 "$STAGE/$_sf_name" 2>/dev/null
  if $INIT_NS cp "$STAGE/$_sf_name" "$FAKE/$_sf_name" 2>>"$LOG"; then
    $INIT_NS chmod "$_sf_mode" "$FAKE/$_sf_name" 2>/dev/null
    if [ "$_sf_owner" = "system" ]; then
      $INIT_NS chown 1000:1000 "$FAKE/$_sf_name" 2>/dev/null
    else
      $INIT_NS chown 0:0 "$FAKE/$_sf_name" 2>/dev/null
    fi
    return 0
  fi
  return 1
}

cur=""
if [ "$ENABLE_STD_UEVENT" = "1" ]; then
  cur=$($INIT_NS cat "$FAKE/uevent" 2>/dev/null)
fi
cur_rm=""
if [ "$ENABLE_DYNAMIC_RM" = "1" ]; then
  cur_rm=$($INIT_NS cat "$FAKE/battery_rm" 2>/dev/null)
fi
cur_cycle=""
cur_deep=""
if [ -n "$FAKE_CYCLE" ]; then
  cur_cycle=$($INIT_NS cat "$FAKE/cycle_count" 2>/dev/null)
  [ -z "$cur_cycle" ] && cur_cycle=$(calc_effective_cycle "$last_real_cycle")
  cur_deep=$($INIT_NS cat "$FAKE/deep_dischg_counts" 2>/dev/null)
  [ -z "$cur_deep" ] && cur_deep=$(calc_effective_deep "$last_real_deep")
fi

log "started pid=$$ interval=${INTERVAL}s rsys=$HAVE_RSYS fcc=$FCC cycle=${cur_cycle:-real}(base=${BASE_REAL_CYCLE:-none}) deep=${cur_deep:-real}(base=${BASE_REAL_DEEP_DISCHG:-none}) dyn_rm=$ENABLE_DYNAMIC_RM ef=${EF_OVERRIDE:-real} static=[${STATIC_FILES# }] history=$ENABLE_HISTORY_SPOOF"

snap_tick=0
while true; do
  # 关闭模块或挂载被 cleanup/外部卸载后自动退出
  if [ "$ENABLED" != "1" ] || ! is_mounted "$BATT/battery_fcc"; then
    log "disabled or core mount gone; exit"
    break
  fi

  # 1) 实时读取底层真实循环与深放计数，随真实充电/深放自然递增
  if [ "$HAVE_RSYS" = "1" ]; then
    _read_line "$R_PSY/cycle_count"
    case "$_v" in
      ''|*[!0-9]*) ;;
      *)
        if [ "$_v" != "$last_real_cycle" ]; then
          last_real_cycle="$_v"
          printf '%s\n' "$last_real_cycle" > "$STAGE/real_cycle" 2>/dev/null
        fi
        ;;
    esac
    _read_line "$R_COMMON/deep_dischg_counts"
    case "$_v" in
      ''|*[!0-9]*) ;;
      *)
        if [ "$_v" != "$last_real_deep" ]; then
          last_real_deep="$_v"
          printf '%s\n' "$last_real_deep" > "$STAGE/real_deep_dischg" 2>/dev/null
        fi
        ;;
    esac
  fi

  cycle_arg=""
  if [ -n "$FAKE_CYCLE" ]; then
    new_cycle=$(calc_effective_cycle "$last_real_cycle")
    cycle_arg="$new_cycle"
    if [ -n "$new_cycle" ] && [ "$new_cycle" != "$cur_cycle" ]; then
      cyc_ok=1
      printf '%s\n' "$new_cycle" > "$STAGE/cycle_count" 2>>"$LOG" && sync_fake cycle_count 444 root || cyc_ok=0
      printf '%s\n' "$new_cycle" > "$STAGE/battery_cc" 2>>"$LOG" && sync_fake battery_cc 444 root || cyc_ok=0
      printf '%s\n' "$new_cycle" > "$STAGE/battery_ui_cc" 2>>"$LOG" && sync_fake battery_ui_cc 644 system || cyc_ok=0
      if [ -s "$R_BATT/aging_ffc_data" ]; then
        if awk -F, -v OFS=, -v c="$new_cycle" '{ if (NF >= 5) { $5=c } print }' \
            "$R_BATT/aging_ffc_data" > "$STAGE/aging_ffc_data.new" 2>>"$LOG" && [ -s "$STAGE/aging_ffc_data.new" ]; then
          mv "$STAGE/aging_ffc_data.new" "$STAGE/aging_ffc_data" 2>/dev/null
          sync_fake aging_ffc_data 644 system || cyc_ok=0
        else
          rm -f "$STAGE/aging_ffc_data.new"
          cyc_ok=0
        fi
      fi
      if [ "$cyc_ok" = "1" ]; then
        log "cycle incremented: ${cur_cycle:-?} -> $new_cycle (real=${last_real_cycle:-?})"
        cur_cycle="$new_cycle"
      else
        log "cycle sync FAILED (target=$new_cycle)"
      fi
    fi

    new_deep=$(calc_effective_deep "$last_real_deep")
    if [ -n "$new_deep" ] && [ "$new_deep" != "$cur_deep" ]; then
      if printf '%s\n' "$new_deep" > "$STAGE/deep_dischg_counts" 2>>"$LOG" &&
         sync_fake deep_dischg_counts 644 system; then
        log "deep_dischg incremented: ${cur_deep:-?} -> $new_deep (real=${last_real_deep:-?})"
        cur_deep="$new_deep"
      else
        log "deep_dischg sync FAILED (target=$new_deep)"
      fi
    fi
  fi
  H_EFF_CYCLE="$cycle_arg"

  # 2) 动态剩余容量：仅在计算值变化时写盘
  rm_arg=""
  rm_changed=0
  if [ "$ENABLE_DYNAMIC_RM" = "1" ]; then
    new_rm=$(calc_rm "$FCC" "$R_BATT" "$R_PSY")
    rm_arg="$new_rm"
    if [ "$new_rm" != "$cur_rm" ]; then
      rm_ok=1
      if [ -r "$R_BATT/battery_rm" ]; then
        if printf '%s\n' "$new_rm" > "$STAGE/battery_rm" 2>>"$LOG" &&
           sync_fake battery_rm 444 root; then
          :
        else
          rm_ok=0
          log "battery_rm sync FAILED"
        fi
      fi
      if [ -r "$R_PSY/charge_counter" ]; then
        if printf '%s\n' "$((new_rm * 1000))" > "$STAGE/charge_counter" 2>>"$LOG" &&
           sync_fake charge_counter 444 root; then
          :
        else
          rm_ok=0
          log "charge_counter sync FAILED"
        fi
      fi
      if [ "$rm_ok" = "1" ]; then
        cur_rm="$new_rm"
        rm_changed=1
      fi
    fi
  fi

  # 3) 动态 uevent：仅在内容变化时写盘
  if [ "$ENABLE_STD_UEVENT" = "1" ]; then
    new=$(build_uevent "$FCC" "$rm_arg" "$EF_OVERRIDE" "$cycle_arg" "$R_PSY" 2>>"$LOG")
    if [ -n "$new" ] && [ "$new" != "$cur" ]; then
      if printf '%s\n' "$new" > "$STAGE/uevent" 2>>"$LOG" &&
         sync_fake uevent 644 root; then
        cur="$new"
      else
        log "uevent sync FAILED"
      fi
    fi
  fi

  # 4) 动态刷新 battery_log_content 与 bcc_parms（有私有真实 sysfs 时按电量变化或每 15 秒同步）
  snap_tick=$((snap_tick + 1))
  if [ "$HAVE_RSYS" = "1" ] && { [ "$rm_changed" = "1" ] || [ "$snap_tick" -ge 5 ]; }; then
    snap_tick=0
    _log_rm="$cur_rm"
    [ -z "$_log_rm" ] && _log_rm=$(calc_rm "$FCC" "$R_BATT" "$R_PSY")
    if [ "$ENABLE_LOG_CONTENT" = "1" ] && [ -s "$R_BATT/battery_log_content" ]; then
      if awk -F, -v OFS=, -v qmax="$FCC" -v soh="$TARGET_HEALTH_PCT" \
          -v rm="$_log_rm" -v fcc="$RAW_FCC" \
          '{ if (NF >= 35) { $31=qmax; $32=soh; $34=rm; $35=fcc } print }' \
          "$R_BATT/battery_log_content" > "$STAGE/battery_log_content.new" 2>>"$LOG" &&
         [ -s "$STAGE/battery_log_content.new" ]; then
        if ! cmp -s "$STAGE/battery_log_content.new" "$STAGE/battery_log_content" 2>/dev/null; then
          mv "$STAGE/battery_log_content.new" "$STAGE/battery_log_content" 2>/dev/null
          sync_fake battery_log_content 444 root || log "battery_log_content sync FAILED"
        else
          rm -f "$STAGE/battery_log_content.new"
        fi
      else
        rm -f "$STAGE/battery_log_content.new"
      fi
    fi
    if [ "$ENABLE_BCC_PARMS" = "1" ] && [ -s "$R_BATT/bcc_parms" ]; then
      if awk -F, -v OFS=, -v q1="$QMAX1" -v q2="$QMAX2" \
          '{ if (NF >= 5) { $4=q1; $5=q2 } print }' \
          "$R_BATT/bcc_parms" > "$STAGE/bcc_parms.new" 2>>"$LOG" &&
         [ -s "$STAGE/bcc_parms.new" ]; then
        if ! cmp -s "$STAGE/bcc_parms.new" "$STAGE/bcc_parms" 2>/dev/null; then
          mv "$STAGE/bcc_parms.new" "$STAGE/bcc_parms" 2>/dev/null
          sync_fake bcc_parms 644 system || log "bcc_parms sync FAILED"
        else
          rm -f "$STAGE/bcc_parms.new"
        fi
      else
        rm -f "$STAGE/bcc_parms.new"
      fi
    fi
  fi

  # 5) 静态/system 可写假文件自恢复（防止系统服务改写回原始值）
  for f in $STATIC_FILES; do
    [ -f "$STAGE/$f" ] || continue
    if ! $INIT_NS cmp -s "$STAGE/$f" "$FAKE/$f" 2>/dev/null; then
      if sync_fake "$f" 644 system; then
        log "restored modified static file: $f"
      else
        log "restore static $f FAILED"
      fi
    fi
  done

  # 6) 历史数据改写（电池日志 CSV / 电池健康历史 JSON）
  if [ "$ENABLE_HISTORY_SPOOF" = "1" ]; then
    history_scan
  fi

  sleep "$INTERVAL"
done

cleanup_exit
