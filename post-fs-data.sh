#!/system/bin/sh
# batt_spoof post-fs-data.sh
# 阶段 1+2：
#   P0 核心：battery_fcc / battery_soh / battery_ui_soh
#   P1 扩展：battery_log_content / bcc_parms / charge_full / energy_full
#   P1 动态剩余容量：battery_rm / charge_counter（由 uevent_daemon.sh 随真实 chip_soc 刷新）
#   可选 FAKE_CYCLE：cycle_count / battery_cc / battery_ui_cc / aging_ffc_data / deep_dischg_counts
#   P2 动态 uevent：先生成初始文件，service.sh 启动 uevent_daemon.sh 周期刷新
# 可逆：重启或执行 cleanup.sh 即恢复，不写真实 sysfs/电量计/分区。
#
# 实现要点（已在本机验证的结论）：
#   1) su/ksu 进程与 init 挂载命名空间不同，因此 tmpfs 挂载、文件拷贝、
#      bind mount 全部通过 `nsenter -t 1 -m --` 在 init 命名空间执行；
#   2) ksu 域无法对 /data 文件执行 chcon，所以把假文件放在以
#      context=u:object_r:sysfs_battery_supply:s0 挂载的 tmpfs 上，
#      文件自动继承正确 SELinux 标签，system/应用均可读。
case "$0" in
  */*) MODDIR=$(cd "${0%/*}" 2>/dev/null && pwd) || exit 1 ;;
  *)   MODDIR=$(pwd) ;;
esac
# shellcheck disable=SC1091
. "$MODDIR/config.sh"

# 默认不启用：未在 WebUI 中开启时不挂载、不写日志、不动任何数据
if [ "$ENABLED" != "1" ]; then
  exit 0
fi

FAKE="$MODDIR/fake"
STAGE="$MODDIR/stage"
LOG="$MODDIR/mount.log"
INIT_NS="nsenter -t 1 -m --"

log() { echo "$(date '+%F %T') $*" >> "$LOG"; }

mkdir -p "$FAKE" "$STAGE"
trim_log "$LOG"
log "--- post-fs-data run start ---"

# 1) 等待真实节点就绪（驱动/异步 probe；最多约 20 秒）
i=0
while [ $i -lt 40 ]; do
  ready=1
  [ -r "$BATT/design_capacity" ] || ready=0
  [ -r "$BATT/battery_fcc" ] || ready=0
  [ "$ENABLE_LOG_CONTENT" = "1" ] && { [ -s "$BATT/battery_log_content" ] || ready=0; }
  [ "$ENABLE_BCC_PARMS" = "1" ] && { [ -s "$BATT/bcc_parms" ] || ready=0; }
  [ "$ENABLE_STD_CHARGE_FULL" = "1" ] && { [ -r "$PSY/charge_full" ] || ready=0; }
  [ "$ENABLE_DYNAMIC_RM" = "1" ] && { [ -r "$BATT/chip_soc" ] || [ -r "$PSY/capacity" ] || ready=0; }
  [ "$ready" = "1" ] && break
  sleep 0.5 2>/dev/null || sleep 1
  i=$((i+1))
done
if [ "$ready" != "1" ]; then
  log "real battery nodes not ready after wait; abort (service.sh will retry)"
  exit 0
fi

# 2) 计算目标值并生成暂存文件（/data 上，最终会被拷入带标签的 tmpfs）
_read_line "$BATT/design_capacity"
case "$_v" in ''|*[!0-9]*|0) DESIGN=6700 ;; *) DESIGN="$_v" ;; esac
FCC=$(( (DESIGN * TARGET_HEALTH_PCT + 50) / 100 ))
QMAX1=$(( FCC / 2 ))
QMAX2=$(( FCC - QMAX1 ))
RAW_FCC=$(( FCC - 10 * TARGET_HEALTH_PCT ))
[ "$RAW_FCC" -lt 0 ] && RAW_FCC=0
read_real_soc
REAL_SOC="$_v"
FAKE_RM=$(( (FCC * REAL_SOC + 50) / 100 ))
# 读取挂载前的真实循环与深放次数（已挂载时通过私有 sysfs 读取），用于增量计算与历史换算
REAL_CYCLE=""
REAL_DEEP_DISCHG=""
while IFS='=' read -r _rk _rv; do
  case "$_rk" in
    REAL_CYCLE) REAL_CYCLE="$_rv" ;;
    REAL_DEEP_DISCHG) REAL_DEEP_DISCHG="$_rv" ;;
  esac
done <<EOF
$(read_real_sysfs_vals "$MODDIR")
EOF
ensure_cycle_base "$MODDIR" "$REAL_CYCLE" "$REAL_DEEP_DISCHG"
case "$REAL_CYCLE" in ''|*[!0-9]*) ;; *) printf '%s\n' "$REAL_CYCLE" > "$STAGE/real_cycle" ;; esac
case "$REAL_DEEP_DISCHG" in ''|*[!0-9]*) ;; *) printf '%s\n' "$REAL_DEEP_DISCHG" > "$STAGE/real_deep_dischg" ;; esac
EFF_CYCLE=""
EFF_DEEP="$FAKE_DEEP_DISCHG"
if [ -n "$FAKE_CYCLE" ]; then
  EFF_CYCLE=$(calc_effective_cycle "$REAL_CYCLE")
  EFF_DEEP=$(calc_effective_deep "$REAL_DEEP_DISCHG")
fi

# 核心 3 节点
printf '%s\n' "$FCC" > "$STAGE/battery_fcc"
printf '%s\n' "$TARGET_HEALTH_PCT" > "$STAGE/battery_soh"
printf '%s\n' "$TARGET_HEALTH_PCT" > "$STAGE/battery_ui_soh"

# P1：battery_log_content（41 字段，保留前导逗号；$31=qmax $32=soh $34=rm $35=raw_fcc）
if [ "$ENABLE_LOG_CONTENT" = "1" ]; then
  awk -F, -v OFS=, -v qmax="$FCC" -v soh="$TARGET_HEALTH_PCT" \
      -v rm="$FAKE_RM" -v fcc="$RAW_FCC" \
      '{ if (NF >= 35) { $31=qmax; $32=soh; $34=rm; $35=fcc } print }' \
      "$BATT/battery_log_content" > "$STAGE/battery_log_content" 2>>"$LOG" || {
    log "generate battery_log_content FAILED"
  }
fi

# P1：bcc_parms（$4=qmax_1 $5=qmax_2；其余字段保留）
if [ "$ENABLE_BCC_PARMS" = "1" ]; then
  awk -F, -v OFS=, -v q1="$QMAX1" -v q2="$QMAX2" \
      '{ if (NF >= 5) { $4=q1; $5=q2 } print }' \
      "$BATT/bcc_parms" > "$STAGE/bcc_parms" 2>>"$LOG" || {
    log "generate bcc_parms FAILED"
  }
fi

# P1：标准 charge_full（µAh）与 energy_full（与 bcc_parms 中 qmax_2 一致）
EF_OVERRIDE=""
if [ "$ENABLE_STD_CHARGE_FULL" = "1" ]; then
  printf '%s\n' "$(( FCC * 1000 ))" > "$STAGE/charge_full"
  if [ -r "$PSY/energy_full" ]; then
    _read_line "$PSY/energy_full"
    case "$_v" in
      ''|*[!0-9]*|0) ;;
      *) EF_OVERRIDE="$QMAX2"; printf '%s\n' "$QMAX2" > "$STAGE/energy_full" ;;
    esac
  fi
fi

# P1：动态剩余容量（初始值；运行后由 uevent_daemon.sh 随真实 chip_soc 刷新）
RM_OVERRIDE=""
if [ "$ENABLE_DYNAMIC_RM" = "1" ]; then
  RM_OVERRIDE="$FAKE_RM"
  [ -r "$BATT/battery_rm" ] && printf '%s\n' "$FAKE_RM" > "$STAGE/battery_rm"
  [ -r "$PSY/charge_counter" ] && printf '%s\n' "$(( FAKE_RM * 1000 ))" > "$STAGE/charge_counter"
fi

# 可选：FAKE_CYCLE 同步覆盖循环与深放相关节点（按真实增量动态递增）
if [ -n "$FAKE_CYCLE" ]; then
  printf '%s\n' "$EFF_CYCLE" > "$STAGE/cycle_count"
  printf '%s\n' "$EFF_CYCLE" > "$STAGE/battery_cc"
  printf '%s\n' "$EFF_CYCLE" > "$STAGE/battery_ui_cc"
  awk -F, -v OFS=, -v c="$EFF_CYCLE" \
      '{ if (NF >= 5) { $5=c } print }' \
      "$BATT/aging_ffc_data" > "$STAGE/aging_ffc_data" 2>>"$LOG" || {
    log "generate aging_ffc_data FAILED"
  }
  printf '%s\n' "$EFF_DEEP" > "$STAGE/deep_dischg_counts"
fi

# P2：动态 uevent 初始文件（运行后由 uevent_daemon.sh 周期重建）
if [ "$ENABLE_STD_UEVENT" = "1" ]; then
  build_uevent "$FCC" "$RM_OVERRIDE" "$EF_OVERRIDE" "$EFF_CYCLE" > "$STAGE/uevent"
fi

chmod 644 "$STAGE"/* 2>/dev/null
log "target=${TARGET_HEALTH_PCT}% design=${DESIGN} fcc=${FCC} soc=${REAL_SOC} rm=${FAKE_RM} qmax=${QMAX1}/${QMAX2} raw_fcc=${RAW_FCC} cycle=${EFF_CYCLE:-real}(real=${REAL_CYCLE:-?}) deep=${EFF_DEEP}(real=${REAL_DEEP_DISCHG:-?}) dyn_rm=${ENABLE_DYNAMIC_RM}"

# 3) 确保带 sysfs_battery_supply 标签的 tmpfs 已挂在 init 命名空间的 $FAKE
if awk -v d="$FAKE" '$5==d{f=1} END{exit !f}' /proc/1/mountinfo; then
  log "tmpfs already mounted at $FAKE"
else
  if $INIT_NS mount -t tmpfs -o size=1m,context=u:object_r:sysfs_battery_supply:s0 tmpfs "$FAKE" 2>>"$LOG"; then
    log "tmpfs mounted at $FAKE"
  else
    log "tmpfs mount FAILED at $FAKE"
    exit 1
  fi
fi

# 4) 把暂存文件同步到 tmpfs，并 bind 挂载到 init 命名空间
sync_one() {
  f="$1"; mode="$2"; owner="$3"
  if [ ! -s "$STAGE/$f" ]; then
    log "empty stage file $f; skip"
    return 1
  fi
  if ! $INIT_NS cmp -s "$STAGE/$f" "$FAKE/$f" 2>/dev/null; then
    if $INIT_NS cp "$STAGE/$f" "$FAKE/$f" 2>>"$LOG"; then
      log "synced $f -> tmpfs"
    else
      log "copy FAILED $f"
      return 1
    fi
  fi
  $INIT_NS chmod "$mode" "$FAKE/$f" 2>/dev/null
  if [ "$owner" = "system" ]; then
    $INIT_NS chown 1000:1000 "$FAKE/$f" 2>/dev/null
  else
    $INIT_NS chown 0:0 "$FAKE/$f" 2>/dev/null
  fi
  return 0
}

mount_one() {
  src="$1"; dst="$2"
  real=$(readlink -f "$dst")
  if [ ! -e "$real" ]; then
    log "missing target $dst"
    return 1
  fi
  if is_mounted "$dst"; then
    log "already mounted $real"
    return 0
  fi
  if $INIT_NS mount --bind "$src" "$dst" 2>>"$LOG"; then
    log "mounted $dst <- $src"
    return 0
  else
    log "mount FAILED $dst <- $src"
    return 1
  fi
}

rc=0
while IFS='|' read -r name dst mode owner; do
  [ -n "$dst" ] || continue
  sync_one "$name" "$mode" "$owner" || { rc=1; continue; }
  mount_one "$FAKE/$name" "$dst" || rc=1
done <<EOF
$(target_specs)
EOF

# 5) 把已挂载目标 + fake tmpfs 注册到 KernelSU kernel umount 列表（对普通 app 隐藏）
if [ "$ENABLE_MOUNT_HIDE" = "1" ]; then
  if apply_mount_hide "$MODDIR"; then
    log "mount hide applied (ksu kernel_umount)"
  else
    log "mount hide unavailable (ksud not found)"
  fi
fi

log "done rc=$rc"
exit $rc
