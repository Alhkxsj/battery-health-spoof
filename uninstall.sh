#!/system/bin/sh
# batt_spoof uninstall.sh — 模块被卸载时立即撤销挂载、运行守护与 kernel umount 条目
case "$0" in
  */*) MODDIR=$(cd "${0%/*}" 2>/dev/null && pwd) || exit 1 ;;
  *)   MODDIR=$(pwd) ;;
esac
sh "$MODDIR/cleanup.sh"
