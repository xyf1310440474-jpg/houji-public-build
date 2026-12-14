#!/system/bin/sh
# memcomp 内存压缩支持 + zram 只读状态（v2）
#
# memcomp（内核 CONFIG_MEMCOMP）通过 /sys/kernel/mm/memcomp/ 暴露：
#   compressor —— 当前压缩器（lz4/zstd），写入即热切：新压入页走新算法，
#                 已压页保留原解码器，重启恢复默认（CONFIG_MEMCOMP_DEFAULT_COMPRESSOR）。
#   stat       —— logical / compressed / pool 字节（前两者含已写回 swap 的条目）。
#
# 注意：memcomp 与 zram 互斥（内核 ZRAM=n）。memcomp 不可用时所有函数优雅降级。
# zram 只读状态保留：干净版内核（未启用 memcomp）上仍可看压缩比。
# 旧 zram 压缩算法切换已移除（OS4 上动 zram comp_algorithm 会无限重启）。

ZRAM_DEV=/sys/block/zram0
MC_ROOT=/sys/kernel/mm/memcomp

# ---------- memcomp ----------

# memcomp 是否可用（节点存在即可用）
memcomp_available() {
    [ -r "$MC_ROOT/compressor" ]
}

# 当前压缩器（如 lz4 / zstd）
memcomp_current() {
    [ -r "$MC_ROOT/compressor" ] || return 1
    IFS= read -r _mc < "$MC_ROOT/compressor" 2>/dev/null || return 1
    printf '%s' "$_mc"
}

# 压缩池状态：输出 logical/compressed/pool 三列
memcomp_stat() {
    [ -r "$MC_ROOT/stat" ] || return 1
    cat "$MC_ROOT/stat" 2>/dev/null
}

# 切换压缩器（热切，写节点 + 回读校验；失败返回非 0）
memcomp_switch() {
    _mc_target=$1
    [ -n "$_mc_target" ] || { log perf "memcomp: 目标压缩器为空"; return 1; }
    memcomp_available || { log perf "memcomp: 内核未启用 memcomp，跳过"; return 2; }

    _mc_before=$(memcomp_current 2>/dev/null) || _mc_before=""
    [ "$_mc_before" = "$_mc_target" ] && { log perf "memcomp: 已是 $_mc_target"; return 0; }

    case "$_mc_target" in
        lz4|zstd) ;; # memcomp 内建支持的两个压缩器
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

# ---------- zram 只读状态（干净版内核仍可用） ----------

# 当前 zram 算法（方括号标注项；只读，不再切换）
zram_current() {
    [ -r "$ZRAM_DEV/comp_algorithm" ] || return 1
    IFS= read -r _za < "$ZRAM_DEV/comp_algorithm" 2>/dev/null || return 1
    case "$_za" in
        *'['*']'*) _zcur=${_za#*\[}; _zcur=${_zcur%%\]*} ;;
        *)         _zcur=${_za%% *} ;;
    esac
    printf '%s' "$_zcur"
}

# 显示 zram 只读状态
zram_status() {
    echo "=== zram 状态（只读） ==="
    echo -n "当前算法 : "; zram_current 2>/dev/null || echo "?"
    echo -n "disksize : "; cat "$ZRAM_DEV/disksize" 2>/dev/null || echo "?"
    if [ -r "$ZRAM_DEV/mm_stat" ]; then
        IFS=' ' read -r _o _c _r < "$ZRAM_DEV/mm_stat" 2>/dev/null
        if is_num "$_o" && is_num "$_c" && [ "$_c" -gt 0 ]; then
            echo "压缩比   : $_o / $_c = $(( _o / _c ))x"
        fi
    fi
}

# 显示 memcomp 状态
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
