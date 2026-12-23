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

# 扩展节点开关（1=启用，0=禁用）
ENABLE_LOG_CONTENT=1
ENABLE_BCC_PARMS=1
ENABLE_STD_CHARGE_FULL=1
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

# ===== 固定路径 =====
BATT=/sys/class/oplus_chg/battery
PSY=/sys/class/power_supply/battery
COMMON=/sys/class/oplus_chg/common
HISTORY_LOG_DIR="${HISTORY_LOG_DIR:-/data/vendor/battery}"
OSHIN_JSON="${OSHIN_JSON:-/data/user_de/0/com.oplus.battery/files/oshin_battery_health.json}"

# ===== 辅助函数 =====
# 输出当前启用的覆盖目标规格：name|dst|mode|owner
target_specs() {
  echo "battery_fcc|$BATT/battery_fcc|444|root"
  echo "battery_soh|$BATT/battery_soh|444|root"
  echo "battery_ui_soh|$BATT/battery_ui_soh|644|system"
  [ "$ENABLE_LOG_CONTENT" = "1" ] && echo "battery_log_content|$BATT/battery_log_content|444|root"
  [ "$ENABLE_BCC_PARMS" = "1" ] && echo "bcc_parms|$BATT/bcc_parms|644|system"
  [ "$ENABLE_STD_CHARGE_FULL" = "1" ] && echo "charge_full|$PSY/charge_full|444|root"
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
  echo "$PSY/cycle_count"
  echo "$BATT/battery_cc"
  echo "$BATT/battery_ui_cc"
  echo "$BATT/aging_ffc_data"
  echo "$COMMON/deep_dischg_counts"
  echo "$PSY/uevent"
}

# 读取单行文本文件到变量 _v（不 fork cat；缺文件时返回空串）
_read_line() {
  _v=""
  if [ -r "$1" ]; then
    IFS= read -r _v < "$1" 2>/dev/null || true
  fi
}

# 按真实 power_supply 节点重建 uevent 文本，仅替换 CHARGE_FULL（及 CYCLE_COUNT）
# 优化：用 shell 内建 read 读取节点，避免每次刷新 fork 约 27 个 cat 进程。
build_uevent() {
  fcc="$1"
  if [ -n "$FAKE_CYCLE" ]; then
    cycle="$FAKE_CYCLE"
  else
    _read_line "$PSY/cycle_count"; cycle="$_v"
  fi
  _read_line "$PSY/type";              _type="$_v"
  _read_line "$PSY/status";            _status="$_v"
  _read_line "$PSY/health";            _health="$_v"
  _read_line "$PSY/present";           _present="$_v"
  _read_line "$PSY/charge_type";       _charge_type="$_v"
  _read_line "$PSY/capacity";          _capacity="$_v"
  _read_line "$PSY/voltage_ocv";       _voltage_ocv="$_v"
  _read_line "$PSY/voltage_now";       _voltage_now="$_v"
  _read_line "$PSY/voltage_max";       _voltage_max="$_v"
  _read_line "$PSY/current_now";       _current_now="$_v"
  _read_line "$PSY/temp";              _temp="$_v"
  _read_line "$PSY/technology";        _technology="$_v"
  _read_line "$PSY/charge_counter";    _charge_counter="$_v"
  _read_line "$PSY/charge_full_design"; _charge_full_design="$_v"
  _read_line "$PSY/energy_full";       _energy_full="$_v"
  _read_line "$PSY/model_name";        _model_name="$_v"
  _read_line "$PSY/time_to_full_avg";  _time_to_full_avg="$_v"
  _read_line "$PSY/time_to_full_now";  _time_to_full_now="$_v"
  _read_line "$PSY/time_to_empty_avg"; _time_to_empty_avg="$_v"
  _read_line "$PSY/power_now";         _power_now="$_v"
  _read_line "$PSY/power_avg";         _power_avg="$_v"
  _read_line "$PSY/charge_now";        _charge_now="$_v"
  _read_line "$PSY/voltage_min";       _voltage_min="$_v"
  _read_line "$PSY/capacity_level";    _capacity_level="$_v"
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
