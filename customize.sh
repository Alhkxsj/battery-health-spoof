# batt_spoof customize.sh — 安装/更新时保留用户配置与历史备份
OLDMOD="/data/adb/modules/batt_spoof"

# 仅对脚本设可执行权限，webroot 由管理器自动处理
for f in "$MODPATH"/*.sh; do
  [ -f "$f" ] || continue
  [ "$(basename "$f")" = "customize.sh" ] && continue
  set_perm "$f" 0 0 0755
done

# 模块更新时，把旧目录中的配置、历史备份与状态迁移过来，避免被覆盖丢失
if [ -d "$OLDMOD" ] && [ "$OLDMOD" != "$MODPATH" ]; then
  preserved=0
  for name in settings.conf cycle_base history_state history_cfg history_json_state mount.log; do
    if [ -f "$OLDMOD/$name" ]; then
      cp -af "$OLDMOD/$name" "$MODPATH/$name" 2>/dev/null && preserved=$((preserved + 1))
    fi
  done
  if [ -d "$OLDMOD/history_backup" ]; then
    cp -af "$OLDMOD/history_backup" "$MODPATH/history_backup" 2>/dev/null && preserved=$((preserved + 1))
  fi
  if [ "$preserved" -gt 0 ]; then
    ui_print "- 已保留旧版本的配置与历史备份"
  fi
fi

ui_print "- 默认关闭，重启后在模块 WebUI 中手动开启"
