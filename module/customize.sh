#!/system/bin/sh
# Magisk / KernelSU 安装钩子

SKIPUNZIP=0
ui_print "- houji-bore tweaks: 正在安装"

chmod 0755 "$MODPATH/post-fs-data.sh" "$MODPATH/service.sh" 2>/dev/null
chmod 0755 "$MODPATH/bin/tweaks" 2>/dev/null
chmod 0755 "$MODPATH/lib/"*.sh 2>/dev/null
# WebUI 必须是普通可读文件，管理器用 WebViewAssetLoader 直接读
chmod 0755 "$MODPATH/webroot" 2>/dev/null
chmod 0644 "$MODPATH/webroot/index.html" 2>/dev/null

if command -v set_perm_recursive >/dev/null 2>&1; then
    set_perm_recursive "$MODPATH" 0 0 0755 0644
    set_perm_recursive "$MODPATH/bin" 0 0 0755 0755
    set_perm_recursive "$MODPATH/lib" 0 0 0755 0755
    set_perm_recursive "$MODPATH/webroot" 0 0 0755 0644
fi

# 给一个短路径入口，省得每次敲模块目录
# 注意：安装期间 $MODPATH 是 /data/adb/modules_update/<id>，重启后才搬到
# /data/adb/modules/<id>，modules_update 随即被清空。所以软链必须写「最终路径」，
# 否则第一次重启后 tweaks 就成了断链（v1.3.2 及以前就是这样）。
mkdir -p /data/adb/houji-tweaks 2>/dev/null
rm -f /data/adb/houji-tweaks/tweaks 2>/dev/null
ln -sf /data/adb/modules/houji_tweaks/bin/tweaks /data/adb/houji-tweaks/tweaks 2>/dev/null

if [ -f /data/adb/houji-tweaks/config.conf ]; then
    ui_print "- 检测到已有配置，本次升级不会覆盖"
    # 旧配置里没有新开关时补一行，否则升级后新功能默认是关的，用户以为没生效
    _conf=/data/adb/houji-tweaks/config.conf
    if ! grep -q '^ENABLE_PERF=' "$_conf" 2>/dev/null; then
        printf '\n# v1.2.0 新增：UFS I/O + 内存/zram + TCP 调优\nENABLE_PERF=1\n' >> "$_conf" 2>/dev/null
        ui_print "- 已为旧配置补上 ENABLE_PERF=1（系统调优）"
    fi
    # v1.5.0：功能标识由 n1 改为 freq，旧配置里的 ENABLE_N1 / N1_* 键原地改名，避免设置丢失
    if grep -q 'ENABLE_N1\|N1_' "$_conf" 2>/dev/null; then
        sed -i 's/ENABLE_N1=/ENABLE_FREQ=/g; s/N1_/FREQ_/g' "$_conf" 2>/dev/null
        ui_print "- 已迁移旧配置键：ENABLE_N1/N1_* -> ENABLE_FREQ/FREQ_*"
    fi
    # v1.5.1：去掉 ENABLE_FREQ 开关，档位即开关（default = 原来的关）
    if grep -q '^ENABLE_FREQ=' "$_conf" 2>/dev/null; then
        _olden=$(grep '^ENABLE_FREQ=' "$_conf" | head -1 | cut -d= -f2 | tr -d '"'"'"' \r')
        sed -i '/^ENABLE_FREQ=/d' "$_conf" 2>/dev/null
        if [ "$_olden" = 0 ]; then
            # 原来关着 -> 全部档位行统一写 default（cfg 取最后一行，不能有残留旧档）
            if grep -q '^FREQ_PROFILE=' "$_conf" 2>/dev/null; then
                sed -i 's/^FREQ_PROFILE=.*/FREQ_PROFILE=default/' "$_conf" 2>/dev/null
            else
                printf 'FREQ_PROFILE=default\n' >> "$_conf" 2>/dev/null
            fi
        fi
        # 原来开着 -> 只删开关，保留原 FREQ_PROFILE 档位
        ui_print "- 已把 ENABLE_FREQ 开关迁移为 FREQ_PROFILE 档位（档位即开关）"
    fi
    # 旧配置若还没有调频段，补一份默认（default = 系统默认，不接管）
    if ! grep -q '^FREQ_PROFILE=' "$_conf" 2>/dev/null; then
        printf '\n# CPU 内联调频（档位即开关：default=系统默认不接管）\nFREQ_PROFILE=default\nFREQ_POLL_SEC=2\n' >> "$_conf" 2>/dev/null
        ui_print "- 已为旧配置补上 CPU 内联调频默认段（FREQ_PROFILE=default）"
    fi
    # v1.6.0：新增可选 target_loads 升频曲线（默认关），旧配置补一份默认键值
    if ! grep -q '^ENABLE_TARGET_LOADS=' "$_conf" 2>/dev/null; then
        printf '\n# v1.6.0 新增：target_loads 升频曲线（可选，默认关；值用下划线代替空格）\nENABLE_TARGET_LOADS=0\nFREQ_TL_PS_P0=80_1248000:90\nFREQ_TL_PS_P2=80_960000:85_1612800:90\nFREQ_TL_PS_P5=80_960000:85_1612800:90\nFREQ_TL_PS_P7=80_902400:85_1708800:90\nFREQ_TL_BL_P0=80_1574400:90\nFREQ_TL_BL_P2=80_1708800:85_2131200:90\nFREQ_TL_BL_P5=80_1708800:85_2131200:90\nFREQ_TL_BL_P7=80_1708800:85_2112000:90\nFREQ_TL_PF_P0=80_1574400:90\nFREQ_TL_PF_P2=80_1708800:85_2131200:90\nFREQ_TL_PF_P5=80_1708800:85_2131200:90\nFREQ_TL_PF_P7=80_1708800:85_2112000:90\nFREQ_TL_FT_P0=80_1689600:85\nFREQ_TL_FT_P2=80_2131200:85\nFREQ_TL_FT_P5=80_2131200:85\nFREQ_TL_FT_P7=80_2112000:85\n' >> "$_conf" 2>/dev/null
        ui_print "- 已为旧配置补上 target_loads 升频曲线默认段（默认关）"
    fi
    # v1.8.0：n1魔改版调校——各档独立下限（高档位下限拉高防卡顿）
    if ! grep -q '^FREQ_BL_L0=' "$_conf" 2>/dev/null; then
        printf '\n# v1.8.0 各档下限（n1魔改版调校）\nFREQ_PS_L0=364800\nFREQ_PS_L2=499200\nFREQ_PS_L5=499200\nFREQ_PS_L7=787200\nFREQ_BL_L0=787200\nFREQ_BL_L2=729600\nFREQ_BL_L5=729600\nFREQ_BL_L7=787200\nFREQ_PF_L0=1017600\nFREQ_PF_L2=1075200\nFREQ_PF_L5=960000\nFREQ_PF_L7=1017600\nFREQ_FT_L0=1017600\nFREQ_FT_L2=1286400\nFREQ_FT_L5=1286400\nFREQ_FT_L7=1593600\n' >> "$_conf" 2>/dev/null
        ui_print "- 已为旧配置补上各档下限（n1魔改版调校）"
    fi
    # v1.8.0：新增 Aether 风格线程优化（默认全关）
    if ! grep -q '^ENABLE_SMART=' "$_conf" 2>/dev/null; then
        printf '\n# v1.8.0 新增：Aether 风格线程优化（默认全关）\nENABLE_SMART=0\nSMART_BIND_THREADS=0\nSMART_SCAN_SEC=3\nSMART_RESCAN_ROUNDS=8\n' >> "$_conf" 2>/dev/null
        ui_print "- 已为旧配置补上线程优化段（默认全关）"
    fi
    # v1.5.2：BORE 档位即开关。去 ENABLE_BORE，旧 balance/gaming/battery 都是「上游默认」-> upstream
    if grep -q '^ENABLE_BORE=' "$_conf" 2>/dev/null; then
        _olden=$(grep '^ENABLE_BORE=' "$_conf" | head -1 | cut -d= -f2 | tr -d '"'"'"' \r')
        sed -i '/^ENABLE_BORE=/d' "$_conf" 2>/dev/null
        if [ "$_olden" = 0 ]; then
            sed -i 's/^BORE_PROFILE=.*/BORE_PROFILE=default/' "$_conf" 2>/dev/null
            grep -q '^BORE_PROFILE=' "$_conf" 2>/dev/null || printf 'BORE_PROFILE=default\n' >> "$_conf" 2>/dev/null
        else
            # 原来开着：旧档位名统一换成 upstream（apply_bore 本来就忽略传入值）
            sed -i 's/^BORE_PROFILE=.*/BORE_PROFILE=upstream/' "$_conf" 2>/dev/null
            grep -q '^BORE_PROFILE=' "$_conf" 2>/dev/null || printf 'BORE_PROFILE=upstream\n' >> "$_conf" 2>/dev/null
        fi
        ui_print "- 已把 ENABLE_BORE 迁移为 BORE_PROFILE 档位（default/upstream）"
    fi
    # v1.5.2：ZRAM 档位即开关。去 ENABLE_ZRAM，旧关->default，旧开->保留算法
    if grep -q '^ENABLE_ZRAM=' "$_conf" 2>/dev/null; then
        _olden=$(grep '^ENABLE_ZRAM=' "$_conf" | head -1 | cut -d= -f2 | tr -d '"'"'"' \r')
        sed -i '/^ENABLE_ZRAM=/d' "$_conf" 2>/dev/null
        if [ "$_olden" = 0 ]; then
            sed -i 's/^ZRAM_ALGO=.*/ZRAM_ALGO=default/' "$_conf" 2>/dev/null
            grep -q '^ZRAM_ALGO=' "$_conf" 2>/dev/null || printf 'ZRAM_ALGO=default\n' >> "$_conf" 2>/dev/null
        fi
        # 原来开着：保留原 ZRAM_ALGO（已是具体算法名）
        ui_print "- 已把 ENABLE_ZRAM 迁移为 ZRAM_ALGO 档位（default/具体算法）"
    fi
    # 老配置缺 BORE/ZRAM 档位键时补 default
    grep -q '^BORE_PROFILE=' "$_conf" 2>/dev/null || printf 'BORE_PROFILE=default\n' >> "$_conf" 2>/dev/null
    grep -q '^ZRAM_ALGO=' "$_conf" 2>/dev/null || printf 'ZRAM_ALGO=default\n' >> "$_conf" 2>/dev/null
else
    ui_print "- 首次安装，将使用默认配置"
fi

    # v1.8.0：线程规则 conf（用户可编辑，升级保留）
    DATA_DIR="/data/adb/houji-tweaks"
    [ -d "$DATA_DIR" ] || mkdir -p "$DATA_DIR" 2>/dev/null
    if [ ! -f "$DATA_DIR/threads.conf" ]; then
        cp "$MODPATH/threads.conf" "$DATA_DIR/threads.conf" 2>/dev/null
        chmod 644 "$DATA_DIR/threads.conf" 2>/dev/null
    fi

ui_print "- 配置: /data/adb/houji-tweaks/config.conf"
ui_print "- WebUI: 模块卡片点「打开」；CLI: su -c /data/adb/houji-tweaks/tweaks status"
