# batt_spoof config.sh — 共享配置（由 post-fs-data.sh / service.sh / uevent_daemon.sh / cleanup.sh source）

# ===== 可调参数（默认不启用，什么都不做） =====
# 总开关：0=不启用（默认），1=启用显示伪装。可通过 WebUI 修改并立即应用。
ENABLED=0

# 目标健康度百分比（整数，推荐 75~80）
TARGET_HEALTH_PCT=78

# 是否伪造循环次数：留空 = 保留真实循环次数；设为整数如 80 则同步覆盖循环相关节点
FAKE_CYCLE=""
# FAKE_CYCLE 开启时 deep_dischg_counts 的假值（避免高深放次数与低循环矛盾）
FAKE_DEEP_DISCHG=0
# 设定 FAKE_CYCLE / FAKE_DEEP_DISCHG 时记录的真实基准值（用于随真实充电/深放自然递增）
BASE_REAL_CYCLE=""
BASE_REAL_DEEP_DISCHG=""

# 扩展节点开关（1=启用，0=禁用）
ENABLE_LOG_CONTENT=1
ENABLE_BCC_PARMS=1
# 标准满充容量（charge_full，以及存在且为正整数时的 energy_full）
ENABLE_STD_CHARGE_FULL=1
# 动态剩余容量（battery_rm / charge_counter / uevent 中 CHARGE_COUNTER）
# 按真实 chip_soc（缺省用 capacity）与目标满充容量实时计算，避免剩余容量大于满充容量
ENABLE_DYNAMIC_RM=1
# 动态 uevent 刷新守护（service.sh 启动，post-fs-data.sh 先生成初始文件）
ENABLE_STD_UEVENT=1
# 挂载隐藏：通过 KernelSU 内置 kernel umount 列表，对未被授权 su 的普通 app
# 在其 mount namespace 卸载覆盖路径（system uid 1000 / root / su 视角不受影响）。
# 说明：mountify 只隐藏其自身 overlay 挂载，不会处理本模块的 /sys bind mount；
# 这里直接复用同一 KernelSU 内核机制（post-fs-data.sh / service.sh 自动注册）。
ENABLE_MOUNT_HIDE=1
# 历史数据改写：电池日志 CSV（/data/vendor/battery，由系统每 5 秒追加）与
# 电池健康历史 JSON（com.oplus.battery/files/oshin_battery_health.json）。
# 守护进程会改写已有历史记录，并持续修正之后新写入的记录。
ENABLE_HISTORY_SPOOF=1
KSUD_BIN="${KSUD_BIN:-/data/adb/ksud}"

# WebUI 写入的覆盖配置（不存在时使用上面的默认值）
if [ -n "$MODDIR" ] && [ -f "$MODDIR/settings.conf" ]; then
  # shellcheck disable=SC1091
  . "$MODDIR/settings.conf"
fi

# ===== 参数校验（防止手动改坏 settings.conf 导致算术报错或异常挂载） =====
_clamp_bool() {
  case "$1" in
    1) echo 1 ;;
    *) echo 0 ;;
  esac
}
ENABLED=$(_clamp_bool "$ENABLED")
ENABLE_LOG_CONTENT=$(_clamp_bool "$ENABLE_LOG_CONTENT")
ENABLE_BCC_PARMS=$(_clamp_bool "$ENABLE_BCC_PARMS")
ENABLE_STD_CHARGE_FULL=$(_clamp_bool "$ENABLE_STD_CHARGE_FULL")
ENABLE_DYNAMIC_RM=$(_clamp_bool "$ENABLE_DYNAMIC_RM")
ENABLE_STD_UEVENT=$(_clamp_bool "$ENABLE_STD_UEVENT")
ENABLE_MOUNT_HIDE=$(_clamp_bool "$ENABLE_MOUNT_HIDE")
ENABLE_HISTORY_SPOOF=$(_clamp_bool "$ENABLE_HISTORY_SPOOF")

case "$TARGET_HEALTH_PCT" in
  ''|*[!0-9]*) TARGET_HEALTH_PCT=78 ;;
esac
[ "$TARGET_HEALTH_PCT" -lt 1 ] && TARGET_HEALTH_PCT=1
[ "$TARGET_HEALTH_PCT" -gt 100 ] && TARGET_HEALTH_PCT=100

case "$FAKE_CYCLE" in
  '') ;;
  *[!0-9]*) FAKE_CYCLE="" ;;
  *) [ "$FAKE_CYCLE" -gt 9999 ] && FAKE_CYCLE=9999 ;;
esac

case "$FAKE_DEEP_DISCHG" in
  ''|*[!0-9]*) FAKE_DEEP_DISCHG=0 ;;
  *) [ "$FAKE_DEEP_DISCHG" -gt 999999 ] && FAKE_DEEP_DISCHG=999999 ;;
esac

case "$BASE_REAL_CYCLE" in
  '') ;;
  *[!0-9]*) BASE_REAL_CYCLE="" ;;
  *) [ "$BASE_REAL_CYCLE" -gt 99999 ] && BASE_REAL_CYCLE=99999 ;;
esac

case "$BASE_REAL_DEEP_DISCHG" in
  '') ;;
  *[!0-9]*) BASE_REAL_DEEP_DISCHG="" ;;
  *) [ "$BASE_REAL_DEEP_DISCHG" -gt 999999 ] && BASE_REAL_DEEP_DISCHG=999999 ;;
esac

# ===== 固定路径 =====
BATT="${BATT:-/sys/class/oplus_chg/battery}"
PSY="${PSY:-/sys/class/power_supply/battery}"
COMMON="${COMMON:-/sys/class/oplus_chg/common}"
HISTORY_LOG_DIR="${HISTORY_LOG_DIR:-/data/vendor/battery}"
OSHIN_JSON="${OSHIN_JSON:-/data/user_de/0/com.oplus.battery/files/oshin_battery_health.json}"

# ===== 辅助函数 =====
# 日志体积上限（超过 256 KB 时保留最后 400 行）
trim_log() {
  _lf="$1"
  [ -f "$_lf" ] || return 0
  _lsz=$(wc -c < "$_lf" 2>/dev/null)
  case "$_lsz" in ''|*[!0-9]*) return 0 ;; esac
  if [ "$_lsz" -gt 262144 ]; then
    if tail -n 400 "$_lf" > "$_lf.tmp" 2>/dev/null; then
      mv "$_lf.tmp" "$_lf" 2>/dev/null || rm -f "$_lf.tmp"
    else
      rm -f "$_lf.tmp"
    fi
  fi
}

# 读取单行文本文件到变量 _v（不 fork cat；缺文件时返回空串）
_read_line() {
  _v=""
  if [ -r "$1" ]; then
    IFS= read -r _v < "$1" 2>/dev/null || true
  fi
}

# 查找可用 busybox（KernelSU / APatch / Magisk）
find_busybox() {
  for _bb in /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox /data/adb/magisk/busybox; do
    if [ -x "$_bb" ]; then
      printf '%s\n' "$_bb"
      return 0
    fi
  done
  command -v busybox 2>/dev/null || true
}

# 将当前进程迁出应用 cgroup（防止从 WebUI 启动的守护进程在管理器关闭后被冻结/查杀）
escape_cgroups() {
  for _cg in \
    /sys/fs/cgroup/cgroup.procs \
    /dev/freezer/cgroup.procs \
    /dev/cpuset/cgroup.procs \
    /dev/cpuctl/cgroup.procs \
    /dev/blkio/cgroup.procs \
    /dev/memcg/cgroup.procs; do
    [ -w "$_cg" ] && echo "$$" > "$_cg" 2>/dev/null || true
  done
}

# 读取真实底层 sysfs 值（即使已 bind 挂载也能透过私有 sysfs 挂载读取真实内核节点）
# 输出 KEY=VAL：REAL_FCC / REAL_SOH / REAL_CYCLE / REAL_DEEP_DISCHG / REAL_RM
read_real_sysfs_vals() {
  _mdir="${1:-$MODDIR}"
  _any_mounted=0
  if is_mounted "$BATT/battery_fcc" || is_mounted "$PSY/cycle_count" || is_mounted "$COMMON/deep_dischg_counts"; then
    _any_mounted=1
  fi
  if [ "$_any_mounted" = "0" ]; then
    _read_line "$BATT/battery_fcc"; echo "REAL_FCC=$_v"
    _read_line "$BATT/battery_soh"; echo "REAL_SOH=$_v"
    _read_line "$PSY/cycle_count"; echo "REAL_CYCLE=$_v"
    _read_line "$COMMON/deep_dischg_counts"; echo "REAL_DEEP_DISCHG=$_v"
    _read_line "$BATT/battery_rm"; echo "REAL_RM=$_v"
    return 0
  fi
  _bb=$(find_busybox)
  if [ -n "$_bb" ] && command -v unshare >/dev/null 2>&1 && [ -n "$_mdir" ]; then
    _mp="$_mdir/.rsys"
    mkdir -p "$_mp" 2>/dev/null || true
    # shellcheck disable=SC2016
    _out=$(unshare -m /system/bin/sh -c '
      bb="$1"; mp="$2"
      "$bb" mount --make-rprivate / 2>/dev/null || exit 1
      mount -t sysfs sysfs "$mp" 2>/dev/null || exit 1
      for pair in \
        "REAL_FCC:$mp/class/oplus_chg/battery/battery_fcc" \
        "REAL_SOH:$mp/class/oplus_chg/battery/battery_soh" \
        "REAL_CYCLE:$mp/class/power_supply/battery/cycle_count" \
        "REAL_DEEP_DISCHG:$mp/class/oplus_chg/common/deep_dischg_counts" \
        "REAL_RM:$mp/class/oplus_chg/battery/battery_rm"; do
        k="${pair%%:*}"; p="${pair#*:}"; v=""
        [ -r "$p" ] && IFS= read -r v < "$p" 2>/dev/null || true
        printf "%s=%s\n" "$k" "$v"
      done
      umount "$mp" 2>/dev/null || true
    ' _ "$_bb" "$_mp" 2>/dev/null)
    if [ -n "$_out" ]; then
      printf '%s\n' "$_out"
      return 0
    fi
  fi
  # 回退：从暂存文件或未挂载节点读取
  _v=""; [ -r "$_mdir/stage/real_cycle" ] && _read_line "$_mdir/stage/real_cycle"
  echo "REAL_CYCLE=$_v"
  _v=""; [ -r "$_mdir/stage/real_deep_dischg" ] && _read_line "$_mdir/stage/real_deep_dischg"
  echo "REAL_DEEP_DISCHG=$_v"
  echo "REAL_FCC="
  echo "REAL_SOH="
  echo "REAL_RM="
}

# 加载或初始化循环/深放真实基准值（settings.conf 未携带时回退 cycle_base，兼顾升级平滑过渡）
ensure_cycle_base() {
  _mdir="$1"; _rc="$2"; _rd="$3"
  [ -n "$FAKE_CYCLE" ] || return 0
  _key="${FAKE_CYCLE}:${FAKE_DEEP_DISCHG}"
  _bf="$_mdir/cycle_base"
  if [ -z "$BASE_REAL_CYCLE" ] || [ -z "$BASE_REAL_DEEP_DISCHG" ]; then
    if [ -r "$_bf" ]; then
      IFS='|' read -r _bk _bc _bd < "$_bf" 2>/dev/null || true
      if [ "$_bk" = "$_key" ]; then
        [ -z "$BASE_REAL_CYCLE" ] && BASE_REAL_CYCLE="$_bc"
        [ -z "$BASE_REAL_DEEP_DISCHG" ] && BASE_REAL_DEEP_DISCHG="$_bd"
      fi
    fi
  fi
  _changed=0
  if [ -z "$BASE_REAL_CYCLE" ]; then
    if [ -r "$_mdir/stage/real_cycle" ]; then
      _read_line "$_mdir/stage/real_cycle"
      case "$_v" in ''|*[!0-9]*) ;; *) BASE_REAL_CYCLE="$_v" ;; esac
    fi
    if [ -z "$BASE_REAL_CYCLE" ]; then
      case "$_rc" in ''|*[!0-9]*) ;; *) BASE_REAL_CYCLE="$_rc" ;; esac
    fi
    [ -n "$BASE_REAL_CYCLE" ] && _changed=1
  fi
  if [ -z "$BASE_REAL_DEEP_DISCHG" ]; then
    case "$_rd" in ''|*[!0-9]*) ;; *) BASE_REAL_DEEP_DISCHG="$_rd"; _changed=1 ;; esac
  fi
  if [ "$_changed" = "1" ] && [ -n "$_mdir" ]; then
    if printf '%s|%s|%s\n' "$_key" "$BASE_REAL_CYCLE" "$BASE_REAL_DEEP_DISCHG" > "$_bf.tmp" 2>/dev/null; then
      chmod 600 "$_bf.tmp" 2>/dev/null
      mv "$_bf.tmp" "$_bf" 2>/dev/null || rm -f "$_bf.tmp"
    else
      rm -f "$_bf.tmp"
    fi
  fi
}

# 按真实循环增量计算当前有效循环次数（开启 FAKE_CYCLE 后随真实充电自然递增）
calc_effective_cycle() {
  [ -n "$FAKE_CYCLE" ] || return 0
  _rc="$1"
  _delta=0
  case "$_rc" in
    ''|*[!0-9]*) ;;
    *)
      case "$BASE_REAL_CYCLE" in
        ''|*[!0-9]*) ;;
        *)
          _delta=$((_rc - BASE_REAL_CYCLE))
          [ "$_delta" -lt 0 ] && _delta=0
          ;;
      esac
      ;;
  esac
  _res=$((FAKE_CYCLE + _delta))
  [ "$_res" -gt 9999 ] && _res=9999
  printf '%s\n' "$_res"
}

# 按真实深放增量计算当前有效深放次数（随真实深放自然递增）
calc_effective_deep() {
  _rd="$1"
  _delta=0
  case "$_rd" in
    ''|*[!0-9]*) ;;
    *)
      case "$BASE_REAL_DEEP_DISCHG" in
        ''|*[!0-9]*) ;;
        *)
          _delta=$((_rd - BASE_REAL_DEEP_DISCHG))
          [ "$_delta" -lt 0 ] && _delta=0
          ;;
      esac
      ;;
  esac
  _res=$((FAKE_DEEP_DISCHG + _delta))
  [ "$_res" -gt 999999 ] && _res=999999
  printf '%s\n' "$_res"
}

# 读取当前真实电量百分比（优先 chip_soc，与电池日志 batt_soc 口径一致）
read_real_soc() {
  _bd="${1:-$BATT}"
  _pd="${2:-$PSY}"
  _read_line "$_bd/chip_soc"
  case "$_v" in
    ''|*[!0-9]*) _read_line "$_pd/capacity" ;;
  esac
  case "$_v" in
    ''|*[!0-9]*) _v=100 ;;
  esac
  [ "$_v" -gt 100 ] && _v=100
}

# 按目标 FCC 与实时真实 SOC 计算剩余容量（mAh，四舍五入，与 history.sh 一致）
calc_rm() {
  read_real_soc "${2:-$BATT}" "${3:-$PSY}"
  echo "$(( ($1 * _v + 50) / 100 ))"
}

# 输出当前启用的覆盖目标规格：name|dst|mode|owner
target_specs() {
  echo "battery_fcc|$BATT/battery_fcc|444|root"
  echo "battery_soh|$BATT/battery_soh|444|root"
  echo "battery_ui_soh|$BATT/battery_ui_soh|644|system"
  [ "$ENABLE_LOG_CONTENT" = "1" ] && echo "battery_log_content|$BATT/battery_log_content|444|root"
  [ "$ENABLE_BCC_PARMS" = "1" ] && echo "bcc_parms|$BATT/bcc_parms|644|system"
  if [ "$ENABLE_STD_CHARGE_FULL" = "1" ]; then
    echo "charge_full|$PSY/charge_full|444|root"
    if [ -r "$PSY/energy_full" ]; then
      _read_line "$PSY/energy_full"
      case "$_v" in ''|*[!0-9]*|0) ;; *) echo "energy_full|$PSY/energy_full|444|root" ;; esac
    fi
  fi
  if [ "$ENABLE_DYNAMIC_RM" = "1" ]; then
    [ -r "$BATT/battery_rm" ] && echo "battery_rm|$BATT/battery_rm|444|root"
    [ -r "$PSY/charge_counter" ] && echo "charge_counter|$PSY/charge_counter|444|root"
  fi
  if [ -n "$FAKE_CYCLE" ]; then
    echo "cycle_count|$PSY/cycle_count|444|root"
    echo "battery_cc|$BATT/battery_cc|444|root"
    echo "battery_ui_cc|$BATT/battery_ui_cc|644|system"
    echo "aging_ffc_data|$BATT/aging_ffc_data|644|system"
    echo "deep_dischg_counts|$COMMON/deep_dischg_counts|644|system"
  fi
  [ "$ENABLE_STD_UEVENT" = "1" ] && echo "uevent|$PSY/uevent|644|root"
}

# 全部可能被覆盖的目标路径（cleanup.sh 使用，不依赖当前配置开关）
all_target_dsts() {
  echo "$BATT/battery_fcc"
  echo "$BATT/battery_soh"
  echo "$BATT/battery_ui_soh"
  echo "$BATT/battery_log_content"
  echo "$BATT/bcc_parms"
  echo "$PSY/charge_full"
  echo "$PSY/energy_full"
  echo "$BATT/battery_rm"
  echo "$PSY/charge_counter"
  echo "$PSY/cycle_count"
  echo "$BATT/battery_cc"
  echo "$BATT/battery_ui_cc"
  echo "$BATT/aging_ffc_data"
  echo "$COMMON/deep_dischg_counts"
  echo "$PSY/uevent"
}

# 按真实 power_supply 节点重建 uevent 文本，替换 CHARGE_FULL（以及可选的 CYCLE_COUNT / CHARGE_COUNTER / ENERGY_FULL）
# 优化：用 shell 内建 read 读取节点，避免每次刷新 fork 约 27 个 cat 进程。
build_uevent() {
  fcc="$1"
  rm_override="${2:-}"
  ef_override="${3:-}"
  cycle_override="${4:-}"
  _psy="${5:-$PSY}"
  if [ -n "$cycle_override" ]; then
    cycle="$cycle_override"
  elif [ -n "$FAKE_CYCLE" ]; then
    cycle="$FAKE_CYCLE"
  else
    _read_line "$_psy/cycle_count"; cycle="$_v"
  fi
  if [ -n "$rm_override" ]; then
    _charge_counter=$((rm_override * 1000))
  elif [ "$ENABLE_DYNAMIC_RM" = "1" ]; then
    _rm_tmp=$(calc_rm "$fcc" "$BATT" "$_psy")
    _charge_counter=$((_rm_tmp * 1000))
  else
    _read_line "$_psy/charge_counter"; _charge_counter="$_v"
  fi
  if [ -n "$ef_override" ]; then
    _energy_full="$ef_override"
  else
    _read_line "$_psy/energy_full"; _energy_full="$_v"
  fi
  _read_line "$_psy/type";               _type="$_v"
  _read_line "$_psy/status";             _status="$_v"
  _read_line "$_psy/health";             _health="$_v"
  _read_line "$_psy/present";            _present="$_v"
  _read_line "$_psy/charge_type";        _charge_type="$_v"
  _read_line "$_psy/capacity";           _capacity="$_v"
  _read_line "$_psy/voltage_ocv";        _voltage_ocv="$_v"
  _read_line "$_psy/voltage_now";        _voltage_now="$_v"
  _read_line "$_psy/voltage_max";        _voltage_max="$_v"
  _read_line "$_psy/current_now";        _current_now="$_v"
  _read_line "$_psy/temp";               _temp="$_v"
  _read_line "$_psy/technology";         _technology="$_v"
  _read_line "$_psy/charge_full_design"; _charge_full_design="$_v"
  _read_line "$_psy/model_name";         _model_name="$_v"
  _read_line "$_psy/time_to_full_avg";   _time_to_full_avg="$_v"
  _read_line "$_psy/time_to_full_now";   _time_to_full_now="$_v"
  _read_line "$_psy/time_to_empty_avg";  _time_to_empty_avg="$_v"
  _read_line "$_psy/power_now";          _power_now="$_v"
  _read_line "$_psy/power_avg";          _power_avg="$_v"
  _read_line "$_psy/charge_now";         _charge_now="$_v"
  _read_line "$_psy/voltage_min";        _voltage_min="$_v"
  _read_line "$_psy/capacity_level";     _capacity_level="$_v"
  printf '%s\n' \
    "POWER_SUPPLY_NAME=battery" \
    "POWER_SUPPLY_TYPE=$_type" \
    "POWER_SUPPLY_STATUS=$_status" \
    "POWER_SUPPLY_HEALTH=$_health" \
    "POWER_SUPPLY_PRESENT=$_present" \
    "POWER_SUPPLY_CHARGE_TYPE=$_charge_type" \
    "POWER_SUPPLY_CAPACITY=$_capacity" \
    "POWER_SUPPLY_VOLTAGE_OCV=$_voltage_ocv" \
    "POWER_SUPPLY_VOLTAGE_NOW=$_voltage_now" \
    "POWER_SUPPLY_VOLTAGE_MAX=$_voltage_max" \
    "POWER_SUPPLY_CURRENT_NOW=$_current_now" \
    "POWER_SUPPLY_TEMP=$_temp" \
    "POWER_SUPPLY_TECHNOLOGY=$_technology" \
    "POWER_SUPPLY_CHARGE_COUNTER=$_charge_counter" \
    "POWER_SUPPLY_CYCLE_COUNT=$cycle" \
    "POWER_SUPPLY_CHARGE_FULL_DESIGN=$_charge_full_design" \
    "POWER_SUPPLY_CHARGE_FULL=$((fcc * 1000))" \
    "POWER_SUPPLY_ENERGY_FULL=$_energy_full" \
    "POWER_SUPPLY_MODEL_NAME=$_model_name" \
    "POWER_SUPPLY_TIME_TO_FULL_AVG=$_time_to_full_avg" \
    "POWER_SUPPLY_TIME_TO_FULL_NOW=$_time_to_full_now" \
    "POWER_SUPPLY_TIME_TO_EMPTY_AVG=$_time_to_empty_avg" \
    "POWER_SUPPLY_POWER_NOW=$_power_now" \
    "POWER_SUPPLY_POWER_AVG=$_power_avg" \
    "POWER_SUPPLY_CHARGE_NOW=$_charge_now" \
    "POWER_SUPPLY_VOLTAGE_MIN=$_voltage_min" \
    "POWER_SUPPLY_CAPACITY_LEVEL=$_capacity_level"
}

# 目标路径是否已 bind 挂载（按真实路径比对 init 命名空间 mountinfo）
is_mounted() {
  dst="$1"
  real=$(readlink -f "$dst" 2>/dev/null)
  [ -n "$real" ] && awk -v d="$real" '$5==d{f=1} END{exit !f}' /proc/1/mountinfo
}

# ===== KernelSU kernel umount 挂载隐藏 =====
# 把当前已挂载的覆盖目标（解析后的真实路径）与 fake tmpfs 路径加入 kernel umount 列表。
# 仅在其 mount namespace 生效：zygote 派生且未授权 su 的普通 app 启动时被卸载，
# 因此 app 的 /proc/self/mountinfo 看不到覆盖挂载，仍读到真实节点（本来也无权读 sysfs）。
# 幂等：重复 add 会返回非 0，但不会产生重复条目。
apply_mount_hide() {
  moddir=$(cd "$1" 2>/dev/null && pwd) || return 1
  [ -x "$KSUD_BIN" ] || return 1
  all_target_dsts | while IFS= read -r dst; do
    [ -n "$dst" ] || continue
    real=$(readlink -f "$dst" 2>/dev/null)
    [ -n "$real" ] || continue
    if awk -v d="$real" '$5==d{f=1} END{exit !f}' /proc/1/mountinfo; then
      "$KSUD_BIN" kernel umount add --flags 2 "$real" >/dev/null 2>&1 || true
    fi
  done
  if awk -v d="$moddir/fake" '$5==d{f=1} END{exit !f}' /proc/1/mountinfo; then
    "$KSUD_BIN" kernel umount add --flags 2 "$moddir/fake" >/dev/null 2>&1 || true
  fi
  # kernel_umount 生效前提：通知内核已有模块挂载（mountify 也会调用，幂等）
  "$KSUD_BIN" kernel notify-module-mounted >/dev/null 2>&1 || true
  return 0
}

# 从 kernel umount 列表移除本模块全部可能路径（cleanup.sh / uninstall.sh 使用）
remove_mount_hide() {
  moddir=$(cd "$1" 2>/dev/null && pwd) || return 1
  [ -x "$KSUD_BIN" ] || return 1
  all_target_dsts | while IFS= read -r dst; do
    [ -n "$dst" ] || continue
    real=$(readlink -f "$dst" 2>/dev/null)
    if [ -n "$real" ]; then
      "$KSUD_BIN" kernel umount del "$real" >/dev/null 2>&1 || true
    fi
    "$KSUD_BIN" kernel umount del "$dst" >/dev/null 2>&1 || true
  done
  "$KSUD_BIN" kernel umount del "$moddir/fake" >/dev/null 2>&1 || true
  return 0
}
