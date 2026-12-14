#!/system/bin/sh
# ZRAM 算法切换 + memcomp 内存压缩支持
#
# ZRAM：
#   ZRAM_ALGO=default 时不接管；设置具体算法（lz4kd/zstd/lz4/lzo-rle）时，
#   在开机完成后执行 swapoff -> 写 comp_algorithm -> swapon，并回读校验。
#   lz4kd 需要内核已编入 LZ4KD 补丁栈，并还原官方 LZ4 符号 CRC（本构建链已具备）。
#
# memcomp：
#   内核 CONFIG_MEMCOMP 通过 /sys/kernel/mm/memcomp/ 暴露 compressor/stat。
#   与 ZRAM 分开处理，memcomp 不可用时所有函数优雅降级。

ZRAM_DEV=/dev/block/zram0
ZRAM_NODE=/sys/block/zram0
MC_ROOT=/sys/kernel/mm/memcomp

# ---------- ZRAM ----------

zram_supported() {
    [ -r "$ZRAM_NODE/comp_algorithm" ] || return 1
    cat "$ZRAM_NODE/comp_algorithm" 2>/dev/null
}

zram_current() {
    [ -r "$ZRAM_NODE/comp_algorithm" ] || return 1
    IFS= read -r _za < "$ZRAM_NODE/comp_algorithm" 2>/dev/null || return 1
    case "$_za" in
        *'['*']'*) _zcur=${_za#*\[}; _zcur=${_zcur%%\]*} ;;
        *)         _zcur=${_za%% *} ;;
    esac
    printf '%s' "$_zcur"
}

zram_is_on() {
    while IFS= read -r _zl; do
        case "$_zl" in
            "$ZRAM_DEV"*) return 0 ;;
        esac
    done < /proc/swaps 2>/dev/null
    return 1
}

# 读出 zram0 当前 swap 优先级，切换后按原优先级恢复
zram_priority() {
    while IFS= read -r _zl; do
        case "$_zl" in
            "$ZRAM_DEV"*)
                set -- $_zl
                printf '%s' "${4:--2}"
                return 0
                ;;
        esac
    done < /proc/swaps 2>/dev/null
    printf '%s' -2
}

_swap_restore() {
    _prio=${1:--2}
    case "$_prio" in
        ''|*[!0-9-]*) _prio=-2 ;;
    esac
    swapon -p "$_prio" "$ZRAM_DEV" 2>/dev/null && return 0
    # 老 toybox 不支持 -p 时退化为默认优先级，至少保证 zram 恢复
    swapon "$ZRAM_DEV" 2>/dev/null
}

# 切换 zram 算法。default 由调用方处理，不进入这里。
zram_switch() {
    _ztarget=$1
    [ -n "$_ztarget" ] || { log perf "zram: 目标算法为空"; return 1; }

    case "$_ztarget" in
        lz4kd|zstd|lz4|lzo-rle) ;;
        *) log perf "zram: 不支持的算法 $_ztarget"; return 2 ;;
    esac

    _zsup=$(zram_supported 2>/dev/null) || {
        log perf "zram: 找不到 $ZRAM_NODE/comp_algorithm"
        return 2
    }
    case " $_zsup " in
        *" $_ztarget "*) ;;
        *) log perf "zram: 内核不支持 $_ztarget（支持列表：$_zsup）"; return 2 ;;
    esac

    _zbefore=$(zram_current 2>/dev/null) || _zbefore=""
    [ "$_zbefore" = "$_ztarget" ] && { log perf "zram: 已是 $_ztarget"; return 0; }

    _zwas_on=0
    zram_is_on && _zwas_on=1
    _zprio=$(zram_priority 2>/dev/null)

    if [ "$_zwas_on" = 1 ]; then
        swapoff "$ZRAM_DEV" 2>/dev/null || {
            log perf "zram: swapoff 失败，未改算法"
            return 1
        }
    fi

    if ! printf '%s' "$_ztarget" > "$ZRAM_NODE/comp_algorithm" 2>/dev/null; then
        log perf "zram: 写入 $_ztarget 被拒"
        [ "$_zwas_on" = 1 ] && _swap_restore "$_zprio"
        return 1
    fi

    _zafter=$(zram_current 2>/dev/null) || _zafter=""
    if [ "$_zafter" != "$_ztarget" ]; then
        log perf "zram: 回读不符（$_zafter），切换未生效"
        [ "$_zwas_on" = 1 ] && _swap_restore "$_zprio"
        return 1
    fi

    if [ "$_zwas_on" = 1 ]; then
        _swap_restore "$_zprio" || log perf "zram: 算法已改，但 swapon 恢复失败"
    fi
    log perf "zram: $_zbefore -> $_zafter"
    return 0
}

zram_status() {
    echo "=== zram 状态 ==="
    echo -n "当前算法 : "; zram_current 2>/dev/null || echo "?"
    echo -n "支持算法 : "; zram_supported 2>/dev/null || echo "?"
    echo -n "disksize : "; cat "$ZRAM_NODE/disksize" 2>/dev/null || echo "?"
    echo -n "swap     : "; zram_is_on && echo "on" || echo "off"
    if [ -r "$ZRAM_NODE/mm_stat" ]; then
        IFS=' ' read -r _o _c _r < "$ZRAM_NODE/mm_stat" 2>/dev/null
        if is_num "$_o" && is_num "$_c" && [ "$_c" -gt 0 ]; then
            echo "压缩比   : $_o / $_c = $(( _o / _c ))x"
        fi
    fi
}

# ---------- memcomp ----------

memcomp_available() {
    [ -r "$MC_ROOT/compressor" ]
}

memcomp_current() {
    [ -r "$MC_ROOT/compressor" ] || return 1
    IFS= read -r _mc < "$MC_ROOT/compressor" 2>/dev/null || return 1
    printf '%s' "$_mc"
}

memcomp_stat() {
    [ -r "$MC_ROOT/stat" ] || return 1
    cat "$MC_ROOT/stat" 2>/dev/null
}

memcomp_switch() {
    _mc_target=$1
    [ -n "$_mc_target" ] || { log perf "memcomp: 目标压缩器为空"; return 1; }
    memcomp_available || { log perf "memcomp: 内核未启用 memcomp，跳过"; return 2; }

    _mc_before=$(memcomp_current 2>/dev/null) || _mc_before=""
    [ "$_mc_before" = "$_mc_target" ] && { log perf "memcomp: 已是 $_mc_target"; return 0; }

    case "$_mc_target" in
        lz4|zstd) ;;
        *) log perf "memcomp: 不支持的压缩器 $_mc_target（仅 lz4|zstd）"; return 2 ;;
    esac

    log perf "memcomp: 切换 $_mc_before -> $_mc_target"
    if printf '%s' "$_mc_target" > "$MC_ROOT/compressor" 2>/dev/null; then
        _mc_after=$(memcomp_current 2>/dev/null)
        if [ "$_mc_after" = "$_mc_target" ]; then
            log perf "memcomp: 切换成功 -> $_mc_after"
            return 0
        fi
        log perf "memcomp: 回读不符（$_mc_after），切换未生效"
    else
        log perf "memcomp: compressor 写入被拒"
    fi
    return 1
}

memcomp_status() {
    echo "=== memcomp 状态 ==="
    if ! memcomp_available; then
        echo "未启用（内核无 memcomp 或节点不可读）"
        return 1
    fi
    echo -n "当前压缩器: "; memcomp_current 2>/dev/null || echo "?"
    echo -n "池状态    : "
    memcomp_stat 2>/dev/null | tr '\n' ' ' || echo "?"
    echo ""
}
