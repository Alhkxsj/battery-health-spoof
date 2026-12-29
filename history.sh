#!/system/bin/sh
# batt_spoof history.sh — 历史数据动态改写
#   1) /data/vendor/battery/battery-log-*.csv：系统充电服务每 5 秒追加一行电池日志，
#      其中 batt_qmax / batt_soh / batt_rm / batt_fcc 记录的是真实读数。启用后改写已有行，
#      并持续检查新追加的行（包括日志轮转后的新文件）；异常粘连行保持原样不动。
#   2) /data/user_de/0/com.oplus.battery/files/oshin_battery_health.json：ColorOS 电池健康
#      历史点（points 里的 s=健康度 f=容量 c=循环次数），被改写为设定值；文件被重新写入后
#      会自动再次修正。
# 由 uevent_daemon.sh 周期调用；依赖 config.sh 中的变量与函数。
# 说明：改写会直接修改原文件内容（保留 inode、属主、权限与 SELinux 标签），
#      首次改写前会把原件备份到 $MODDIR/history_backup/；关闭模块不会自动还原历史文件。

[ -n "${STAGE:-}" ] || STAGE="$MODDIR/stage"
[ -n "${LOG:-}" ] || LOG="$MODDIR/mount.log"

_h_log() { echo "$(date '+%F %T') [history] $*" >> "$LOG"; }

H_BACKUP="$MODDIR/history_backup"
H_STATE="$MODDIR/history_state"
H_CFG="$MODDIR/history_cfg"
H_JSON_SIG=""
H_JSON_TICK=0

_h_prepare_backup_dir() {
  mkdir -p "$H_BACKUP" 2>/dev/null
  chmod 700 "$H_BACKUP" 2>/dev/null
}

_h_backup_csv() {
  _f="$1"; _base="$2"; _dest="$H_BACKUP/$_base.gz"; _raw_dest="$H_BACKUP/$_base"
  if [ -f "$_dest" ] || [ -f "$_raw_dest" ]; then return 0; fi
  _h_prepare_backup_dir
  if command -v toybox >/dev/null 2>&1; then
    if toybox gzip -c "$_f" > "$_dest.tmp" 2>/dev/null && [ -s "$_dest.tmp" ]; then
      chmod 600 "$_dest.tmp" 2>/dev/null
      mv "$_dest.tmp" "$_dest" 2>/dev/null && return 0
    fi
    rm -f "$_dest.tmp"
  fi
  cp "$_f" "$_raw_dest.tmp" 2>/dev/null && chmod 600 "$_raw_dest.tmp" 2>/dev/null && mv "$_raw_dest.tmp" "$_raw_dest" 2>/dev/null
}

_h_state_get() {
  [ -f "$H_STATE" ] || return 0
  awk -F'|' -v k="$1" '$1==k{v=$2} END{if(v!="") print v}' "$H_STATE" 2>/dev/null
}

_h_state_set() {
  _tmp="$H_STATE.tmp"
  {
    [ -f "$H_STATE" ] && awk -F'|' -v k="$1" '$1!=k' "$H_STATE" 2>/dev/null
    printf '%s|%s\n' "$1" "$2"
  } > "$_tmp" 2>/dev/null && chmod 600 "$_tmp" 2>/dev/null && mv "$_tmp" "$H_STATE" 2>/dev/null
}

_h_filesize() {
  _fs=$(wc -c < "$1" 2>/dev/null)
  _fs=${_fs# }
  case "$_fs" in
    ''|*[!0-9]*) return 1 ;;
    *) printf '%s\n' "$_fs" ;;
  esac
}

_h_filesig() {
  if command -v toybox >/dev/null 2>&1; then
    toybox stat -c '%s:%Y' "$1" 2>/dev/null && return 0
  fi
  stat -c '%s:%Y' "$1" 2>/dev/null && return 0
  _h_filesize "$1"
}

# 从 CSV 表头解析列号与表头总列数（batt_soc batt_qmax batt_soh batt_rm batt_fcc header_nf）
_h_cols() {
  head -n 1 "$1" 2>/dev/null | tr -d '\r' | awk -F, '
    { for (i=1; i<=NF; i++) {
        if ($i=="batt_soc") s=i; else if ($i=="batt_qmax") q=i;
        else if ($i=="batt_soh") h=i; else if ($i=="batt_rm") r=i;
        else if ($i=="batt_fcc") c=i
      }
      if (s && q && h && r && c) print s, q, h, r, c, NF
    }'
}

# 改写数据行：$qmax=$H_FCC $soh=$TARGET $rm=FCC*soc/100 $fcc=$H_RAW_FCC
# with_header=1 时跳过并原样输出表头；跳过粘连异常行（列数超过表头或首列不是时间戳）
_h_transform() {
  _in="$1"; _out="$2"; _cols="$3"; _with_header="$4"
  awk -F, -v OFS=, -v T="$TARGET_HEALTH_PCT" -v F="$H_FCC" -v RF="$H_RAW_FCC" \
      -v cols="$_cols" -v wh="$_with_header" '
    BEGIN {
      split(cols, a, " ")
      soc=a[1]+0; qmax=a[2]+0; soh=a[3]+0; rm=a[4]+0; fcc=a[5]+0; hnf=a[6]+0
    }
    {
      if (wh=="1" && NR==1) { print; next }
      if (soc && qmax && soh && rm && fcc &&
          NF>=qmax && NF>=soh && NF>=rm && NF>=fcc &&
          (hnf<=0 || NF<=hnf) &&
          $1 ~ /^[0-9]{4}-[0-9]{2}-[0-9]{2}-/) {
        s=$soc+0
        if (s<0) s=0
        if (s>100) s=100
        $qmax=F
        $soh=T
        $rm=int(F*s/100+0.5)
        $fcc=RF
      }
      print
    }
  ' "$_in" > "$_out"
}

_h_prepare_values() {
  _read_line "$BATT/design_capacity"
  case "$_v" in ''|*[!0-9]*|0) H_DESIGN=6700 ;; *) H_DESIGN="$_v" ;; esac
  H_FCC=$(( (H_DESIGN * TARGET_HEALTH_PCT + 50) / 100 ))
  H_RAW_FCC=$(( H_FCC - 10 * TARGET_HEALTH_PCT ))
  [ "$H_RAW_FCC" -lt 0 ] && H_RAW_FCC=0
}

# 改写健康历史 JSON 的 points 数组（s 健康度、f 容量、c 循环次数）
# c 需要用原始值换算，并把每个日期的原始值记在 history_json_state 里，避免每轮扫描重复缩放。
# 优化：按 文件大小:mtime:配置 缓存签名，未变化时跳过 awk（每 10 轮兜底复查一次）。
_h_fix_json() {
  _src="$OSHIN_JSON"
  _cfg_tag="$1"
  _force="${2:-0}"
  [ -f "$_src" ] || return 0

  _eff_fc="${H_EFF_CYCLE:-$FAKE_CYCLE}"
  _rc=""
  if [ -r "$STAGE/real_cycle" ]; then
    IFS= read -r _rc < "$STAGE/real_cycle"
  elif ! is_mounted "$PSY/cycle_count"; then
    _read_line "$PSY/cycle_count"
    _rc="$_v"
  fi
  case "$_rc" in ''|*[!0-9]*|0) _rc="" ;; esac

  _sig="$(_h_filesig "$_src")|$_cfg_tag|$_eff_fc|$_rc"
  H_JSON_TICK=$((H_JSON_TICK + 1))
  if [ "$_force" != "1" ] && [ -n "$H_JSON_SIG" ] && [ "$_sig" = "$H_JSON_SIG" ] && [ "$H_JSON_TICK" -lt 10 ]; then
    return 0
  fi
  H_JSON_TICK=0

  _out="$STAGE/oshin.new"
  _st="$MODDIR/history_json_state"
  _st_new="$STAGE/oshin.state.new"
  rm -f "$_out" "$_st_new"

  _has_nl=$(tail -c 1 "$_src" 2>/dev/null | wc -l)
  case "$_has_nl" in ''|*[!0-9]*) _has_nl=0 ;; esac

  awk -v T="$TARGET_HEALTH_PCT" -v F="$H_FCC" -v FC="$_eff_fc" -v RC="$_rc" \
      -v st="$_st" -v sttmp="$_st_new" -v has_nl="$_has_nl" '
    BEGIN {
      while ((getline l < st) > 0) {
        split(l, a, "|")
        if (a[1] != "") { orig[a[1]]=a[2]; scaled[a[1]]=a[3] }
      }
      close(st)
    }
    {
      if (NR > 1) printf "\n"
      line=$0
      if (match(line, /"points"[ \t]*:[ \t]*\[[^]]*\]/)) {
        ps=RSTART; pl=RLENGTH
        pts=substr(line, ps, pl)
        rest=pts; outp=""
        while (match(rest, /\{[^{}]*\}/)) {
          os=RSTART; ol=RLENGTH
          obj=substr(rest, os, ol)
          sub(/"s"[ \t]*:[ \t]*[0-9]+/, "\"s\":" T, obj)
          sub(/"f"[ \t]*:[ \t]*[0-9]+/, "\"f\":" F, obj)
          if (match(obj, /"d"[ \t]*:[ \t]*"[^"]*"/)) {
            dseg=substr(obj, RSTART, RLENGTH)
            sub(/^"d"[ \t]*:[ \t]*"/, "", dseg)
            sub(/"$/, "", dseg)
            dt=dseg
            if (!(dt in seen)) { seen[dt]=1; order[++n]=dt }
            if (match(obj, /"c"[ \t]*:[ \t]*[0-9]+/)) {
              cseg=substr(obj, RSTART, RLENGTH)
              sub(/^"c"[ \t]*:[ \t]*/, "", cseg)
              old=cseg+0
              if (FC != "" && RC != "") {
                if (dt in orig) {
                  if (scaled[dt] == "" || old != scaled[dt]+0) orig[dt]=old
                } else {
                  orig[dt]=old
                }
                nc=int(orig[dt]*FC/RC+0.5)
                if (nc<1 && orig[dt]>0) nc=1
                scaled[dt]=nc
                sub(/"c"[ \t]*:[ \t]*[0-9]+/, "\"c\":" nc, obj)
              } else if ((dt in orig) && scaled[dt] != "" && old == scaled[dt]+0) {
                # 关闭循环次数伪装时，尽量还原第一次记录的原始值
                sub(/"c"[ \t]*:[ \t]*[0-9]+/, "\"c\":" orig[dt], obj)
                scaled[dt]=""
              }
            }
          }
          outp = outp substr(rest, 1, os-1) obj
          rest = substr(rest, os+ol)
        }
        outp = outp rest
        line = substr(line, 1, ps-1) outp substr(line, ps+pl)
      }
      printf "%s", line
    }
    END {
      if (has_nl > 0) printf "\n"
      if (FC != "" || n > 0) {
        for (i=1; i<=n; i++) {
          d=order[i]
          if (d in orig) printf "%s|%s|%s\n", d, orig[d], scaled[d] > sttmp
        }
        close(sttmp)
      }
    }
  ' "$_src" > "$_out" 2>>"$LOG" || return 1
  [ -s "$_out" ] || return 1
  if cmp -s "$_out" "$_src" 2>/dev/null; then
    if [ -f "$_st_new" ]; then
      if [ ! -f "$_st" ] || ! cmp -s "$_st_new" "$_st" 2>/dev/null; then
        mv "$_st_new" "$_st" 2>/dev/null && chmod 600 "$_st" 2>/dev/null
      fi
    fi
    H_JSON_SIG="$_sig"
    return 0
  fi
  if [ ! -f "$H_BACKUP/oshin_battery_health.json" ]; then
    _h_prepare_backup_dir
    cp -p "$_src" "$H_BACKUP/oshin_battery_health.json" 2>/dev/null || true
    chmod 600 "$H_BACKUP/oshin_battery_health.json" 2>/dev/null
  fi
  if cat "$_out" > "$_src" 2>>"$LOG"; then
    if [ -f "$_st_new" ]; then
      if [ ! -f "$_st" ] || ! cmp -s "$_st_new" "$_st" 2>/dev/null; then
        mv "$_st_new" "$_st" 2>/dev/null && chmod 600 "$_st" 2>/dev/null
      fi
    fi
    H_JSON_SIG="$(_h_filesig "$_src")|$_cfg_tag|$_eff_fc|$_rc"
    _h_log "updated oshin_battery_health.json"
    return 0
  fi
  _h_log "write oshin_battery_health.json FAILED"
  return 1
}

# 整文件重写（同 inode 覆盖，保留属主/权限/标签）
_h_rewrite_full() {
  _f="$1"; _base="$2"
  _cols=$(_h_cols "$_f")
  if [ -z "$_cols" ]; then
    _h_log "cannot parse header $_base"
    return 1
  fi
  _h_backup_csv "$_f" "$_base"
  _tmp="$STAGE/csv.new"
  if ! _h_transform "$_f" "$_tmp" "$_cols" 1 2>>"$LOG"; then
    _h_log "transform FAILED $_base"
    return 1
  fi
  _sz=$(_h_filesize "$_f") || return 1
  if cmp -s "$_tmp" "$_f" 2>/dev/null; then
    _h_state_set "$_base" "$_sz"
    return 0
  fi
  if cat "$_tmp" > "$_f" 2>>"$LOG"; then
    _sz=$(_h_filesize "$_f") || _sz=0
    _h_state_set "$_base" "$_sz"
    _h_log "rewrote $_base ($_sz bytes)"
    return 0
  fi
  _h_log "write FAILED $_base"
  return 1
}

# 字节偏移原地覆盖（优先使用 toybox dd oflag=seek_bytes，避免 bs=1 逐字节系统调用）
_h_write_at() {
  _src="$1"; _dst="$2"; _off="$3"
  dd if="$_src" of="$_dst" bs=4096 seek="$_off" oflag=seek_bytes conv=notrunc >/dev/null 2>&1 && return 0
  dd if="$_src" of="$_dst" bs=1 seek="$_off" conv=notrunc >/dev/null 2>&1
}

# 只处理上次位置之后新增的完整行；字段宽度不变时原地覆盖，否则整文件重写
_h_rewrite_tail() {
  _f="$1"; _base="$2"; _prev="$3"
  _cols=$(_h_cols "$_f")
  [ -n "$_cols" ] || return 1
  _raw="$STAGE/csv.tail.raw"
  _comp="$STAGE/csv.tail"
  tail -c +$((_prev + 1)) "$_f" > "$_raw" 2>/dev/null || return 1
  [ -s "$_raw" ] || return 0
  _nl=$(tail -c 1 "$_raw" 2>/dev/null | wc -l)
  case "$_nl" in ''|*[!0-9]*) _nl=0 ;; esac
  if [ "$_nl" -eq 0 ]; then
    sed '$d' "$_raw" > "$_comp" 2>/dev/null || : > "$_comp"
  else
    cp "$_raw" "$_comp" 2>/dev/null || return 1
  fi
  _ws=$(_h_filesize "$_comp") || _ws=0
  [ "$_ws" -gt 0 ] || return 0
  if [ "$_ws" -gt 65536 ]; then
    _h_rewrite_full "$_f" "$_base"
    return $?
  fi
  _new="$STAGE/csv.new"
  if ! _h_transform "$_comp" "$_new" "$_cols" 0 2>>"$LOG"; then
    _h_log "transform tail FAILED $_base"
    return 1
  fi
  _ns=$(_h_filesize "$_new") || return 1
  if [ "$_ns" = "$_ws" ]; then
    _h_backup_csv "$_f" "$_base"
    if _h_write_at "$_new" "$_f" "$_prev"; then
      _h_state_set "$_base" "$((_prev + _ws))"
      return 0
    fi
    _h_log "tail write FAILED $_base"
    return 1
  fi
  _h_rewrite_full "$_f" "$_base"
}

# 每轮守护循环调用一次
history_scan() {
  [ "$ENABLE_HISTORY_SPOOF" = "1" ] || return 0
  mkdir -p "$STAGE" 2>/dev/null
  _h_prepare_values

  _cfg="$TARGET_HEALTH_PCT|$FAKE_CYCLE|$FAKE_DEEP_DISCHG|$H_FCC|$H_RAW_FCC"
  _old_cfg=""
  _force_json=0
  [ -f "$H_CFG" ] && IFS= read -r _old_cfg < "$H_CFG"
  if [ "$_cfg" != "$_old_cfg" ]; then
    rm -f "$H_STATE"
    H_JSON_SIG=""
    _force_json=1
    printf '%s\n' "$_cfg" > "$H_CFG" 2>/dev/null
  fi

  _h_fix_json "$_cfg" "$_force_json" || _h_log "JSON update FAILED"

  for _f in "$HISTORY_LOG_DIR"/battery-log-*.csv; do
    [ -f "$_f" ] || continue
    _base=${_f##*/}
    _sz=$(_h_filesize "$_f") || continue
    _prev=$(_h_state_get "$_base")
    case "$_prev" in ''|*[!0-9]*) _prev=0 ;; esac
    if [ "$_prev" -gt 0 ] && [ "$_sz" -ge "$_prev" ]; then
      [ "$_sz" -eq "$_prev" ] && continue
      _h_rewrite_tail "$_f" "$_base" "$_prev" || _h_log "tail FAILED $_base"
    else
      _h_rewrite_full "$_f" "$_base" || _h_log "rewrite FAILED $_base"
    fi
  done
  return 0
}
