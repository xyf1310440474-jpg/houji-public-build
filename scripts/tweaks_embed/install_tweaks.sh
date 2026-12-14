#!/system/bin/sh
# 由 houji-bore-kernel 构建链注入到 AnyKernel3 刷机包中。
# 作用：刷内核时顺带把内置的 houji-bore tweaks 模块装进 KSU/Magisk 模块目录。
# 策略：只更新模块文件，不动已有 /data/adb/houji-tweaks/config.conf（保留用户调优）。

TWEAKS_SRC="$AKHOME/tweaks-module"
TWEAKS_ID="houji_tweaks"

if [ ! -d "$TWEAKS_SRC" ]; then
  ui_print " " "  -> 内置 tweaks 模块不存在，跳过"
  return 0 2>/dev/null || exit 0
fi

# 判断 root 管理器
MODROOT=""
if [ -d /data/adb/modules ]; then
  MODROOT="/data/adb/modules"
elif [ -d /data/adb/ksu/modules ]; then
  MODROOT="/data/adb/ksu/modules"
fi

if [ -z "$MODROOT" ]; then
  ui_print " " "  -> 未检测到 KernelSU/Magisk，跳过 tweaks 模块"
  return 0 2>/dev/null || exit 0
fi

DEST="$MODROOT/$TWEAKS_ID"
STAGE="/data/adb/modules_update/$TWEAKS_ID"

ui_print " " "  -> 安装内置 houji-bore tweaks"

# 先放到 modules_update 由管理器在重启后接管；同时直接写入 modules 保证本机立即可用
mkdir -p "$STAGE" 2>/dev/null
cp -a "$TWEAKS_SRC/." "$STAGE/" 2>/dev/null

mkdir -p "$DEST" 2>/dev/null
cp -a "$TWEAKS_SRC/." "$DEST/" 2>/dev/null

# 权限
for d in "$STAGE" "$DEST"; do
  [ -d "$d" ] || continue
  chmod 0755 "$d" 2>/dev/null
  chmod 0644 "$d/module.prop" 2>/dev/null
  [ -f "$d/post-fs-data.sh" ] && chmod 0755 "$d/post-fs-data.sh" 2>/dev/null
  [ -f "$d/service.sh" ] && chmod 0755 "$d/service.sh" 2>/dev/null
  [ -f "$d/uninstall.sh" ] && chmod 0755 "$d/uninstall.sh" 2>/dev/null
  [ -f "$d/customize.sh" ] && chmod 0755 "$d/customize.sh" 2>/dev/null
  [ -d "$d/bin" ] && chmod -R 0755 "$d/bin" 2>/dev/null
  [ -d "$d/lib" ] && chmod -R 0755 "$d/lib" 2>/dev/null
  [ -d "$d/webroot" ] && chmod -R 0755 "$d/webroot" 2>/dev/null
  [ -f "$d/webroot/index.html" ] && chmod 0644 "$d/webroot/index.html" 2>/dev/null
  # 清掉安装钩子，避免管理器重复执行
  rm -f "$d/customize.sh" "$d/update-binary" "$d/updater-script" 2>/dev/null
done

# 配置目录与短路径入口（与模块自身 customize.sh 行为一致，但不覆盖已有 config）
mkdir -p /data/adb/houji-tweaks 2>/dev/null
if [ ! -f /data/adb/houji-tweaks/config.conf ]; then
  [ -f "$DEST/default.conf" ] && cp "$DEST/default.conf" /data/adb/houji-tweaks/config.conf 2>/dev/null
  ui_print " " "  -> 已生成默认配置"
else
  ui_print " " "  -> 检测到已有配置，保留不覆盖"
fi

rm -f /data/adb/houji-tweaks/tweaks 2>/dev/null
ln -sf "$DEST/bin/tweaks" /data/adb/houji-tweaks/tweaks 2>/dev/null

# 让管理器在下次启动时识别为已安装且启用
[ -d "$DEST" ] && rm -f "$DEST/disable" "$DEST/remove" 2>/dev/null

ui_print " " "  -> tweaks 模块已安装到 $DEST"
ui_print " " "  -> 配置: /data/adb/houji-tweaks/config.conf"
