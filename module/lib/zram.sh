#!/system/bin/sh
# ZRAM 只读状态 + memcomp 内存压缩支持
#
# ZRAM 算法由内核编译期决定（CONFIG_ZRAM_DEF_COMP），运行时 comp_algorithm
# 节点实测不可写（swapoff 后写仍被内核拒绝），因此这里只做只读展示。
# LZ4KD 在 houji 内核里是默认算法，开机即为 [lz4kd]。
#
# memcomp：内核 CONFIG_MEMCOMP 通过 /sys/kernel/mm/memcomp/ 暴露 compressor/stat。
# 与 ZRAM 分开处理，memcomp 不可用时所有函数优雅降级。

ZRAM_DEV=/dev/block/zram0
ZRAM_NODE=/sys/block/zram0
MC_ROOT=/sys/kernel/mm/memcomp

# ---------- ZRAM（只读） ----------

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

zram_status() {
    echo "=== zram 状态（算法由内核编译期决定，只读） ==="
    echo -n "当前算法 : "; zram_current 2>/dev/null || echo "?"
    echo -n "支持算法 : "; zram_supported 2>/dev/null || echo "?"
    echo -n "disksize : "; cat "$ZRAM_NODE/disksize" 2>/dev/null || echo "?"
    echo -n "swap     : "; grep -q "$ZRAM_DEV" /proc/swaps 2>/dev/null && echo "on" || echo "off"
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
        lz4|zstd|lz4kd) ;;
        *) log perf "memcomp: 不支持的压缩器 $_mc_target（仅 lz4|zstd|lz4kd）"; return 2 ;;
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
    [ -r "$MC_ROOT/tiered" ] && echo "分层压缩  : $(memcomp_tiered_get 2>/dev/null)"
    [ -r "$MC_ROOT/zstd_level" ] && echo "ZSTD 等级 : $(memcomp_zstd_level_get 2>/dev/null)"
    if [ -r "$MC_ROOT/codec_stats" ]; then
        echo "分算法统计:"
        sed 's/^/  /' "$MC_ROOT/codec_stats" 2>/dev/null
    fi
    [ -r "$MC_ROOT/sddc/enabled" ] && echo "SDDC      : enabled=$(cat "$MC_ROOT/sddc/enabled" 2>/dev/null) aliases=$(cat "$MC_ROOT/sddc/aliases" 2>/dev/null) deltas=$(cat "$MC_ROOT/sddc/deltas" 2>/dev/null)"
    [ -r "$MC_ROOT/zms/enabled" ] && echo "ZMS       : enabled=$(cat "$MC_ROOT/zms/enabled" 2>/dev/null) written_mb=$(cat "$MC_ROOT/zms/lifetime_written_mb" 2>/dev/null)"
}

# ---------- memcomp 扩展节点（tiered / zstd_level / zms）----------
memcomp_tiered_get() {
    [ -r "$MC_ROOT/tiered" ] || return 1
    IFS= read -r _v < "$MC_ROOT/tiered" || return 1
    printf '%s' "$_v"
}
memcomp_tiered_set() {
    case "${1:-}" in 0|1) ;; *) return 2 ;; esac
    memcomp_available || return 2
    [ -w "$MC_ROOT/tiered" ] || return 2
    printf '%s' "$1" > "$MC_ROOT/tiered" 2>/dev/null || return 1
    _v=$(memcomp_tiered_get 2>/dev/null) || _v=""
    [ "$_v" = "$1" ] || return 1
    log perf "memcomp: tiered -> $1"
    return 0
}
memcomp_zstd_level_get() {
    [ -r "$MC_ROOT/zstd_level" ] || return 1
    IFS= read -r _v < "$MC_ROOT/zstd_level" || return 1
    printf '%s' "$_v"
}
memcomp_zstd_level_set() {
    case "${1:-}" in 1|2|3) ;; *) return 2 ;; esac
    memcomp_available || return 2
    [ -w "$MC_ROOT/zstd_level" ] || return 2
    printf '%s' "$1" > "$MC_ROOT/zstd_level" 2>/dev/null || return 1
    _v=$(memcomp_zstd_level_get 2>/dev/null) || _v=""
    [ "$_v" = "$1" ] || return 1
    log perf "memcomp: zstd_level -> $1"
    return 0
}
memcomp_zms_set() {
    case "${1:-}" in 0|1) ;; *) return 2 ;; esac
    [ -w "$MC_ROOT/zms/enabled" ] || return 2
    printf '%s' "$1" > "$MC_ROOT/zms/enabled" 2>/dev/null || return 1
    _v=""; IFS= read -r _v < "$MC_ROOT/zms/enabled" 2>/dev/null
    [ "$_v" = "$1" ] || return 1
    log perf "memcomp: zms enabled -> $1"
    return 0
}

memcomp_sddc_set() {
    case "${1:-}" in 0|1) ;; *) return 2 ;; esac
    [ -w "$MC_ROOT/sddc/enabled" ] || return 2
    printf '%s' "$1" > "$MC_ROOT/sddc/enabled" 2>/dev/null || return 1
    _v=""; IFS= read -r _v < "$MC_ROOT/sddc/enabled" 2>/dev/null
    [ "$_v" = "$1" ] || return 1
    log perf "memcomp: sddc enabled -> $1"
    return 0
}

# 开机/应用配置时按 config.conf 套用 memcomp 的新开关（缺省 1/2/1/1）
memcomp_apply_conf() {
    memcomp_available 2>/dev/null || return 0
    memcomp_tiered_set "$(cfg MEMCOMP_TIERED 1)" 2>/dev/null || true
    memcomp_zstd_level_set "$(cfg MEMCOMP_ZSTD_LEVEL 2)" 2>/dev/null || true
    # SDDC 已停用（稳定性未过关，等上游公开修复后再开）
    memcomp_sddc_set 0 2>/dev/null || true
    _mz=$(cfg MEMCOMP_ZMS 1)
    [ "$_mz" = default ] || memcomp_zms_set "$_mz" 2>/dev/null || true
    return 0
}

# ---------- ZMS 回写缓冲：swapfile 由模块管（开机 swapon） ----------
MEMCOMP_ZMS_SWAPFILE=${MEMCOMP_ZMS_SWAPFILE:-/data/adb/houji-tweaks/swapfile}

memcomp_zms_swap_up() {
    _mb=$(cfg MEMCOMP_ZMS_SWAP_MB 512); is_num "$_mb" || _mb=0
    [ "$_mb" -gt 0 ] || { log perf "memcomp: zms swap 未配置（MEMCOMP_ZMS_SWAP_MB=0）"; return 0; }
    _zmsf="$MEMCOMP_ZMS_SWAPFILE"
    # 已挂上就直接返回
    grep -q "$_zmsf" /proc/swaps 2>/dev/null && return 0
    if [ ! -f "$_zmsf" ] || [ "$(stat -c %s "$_zmsf" 2>/dev/null || echo 0)" != "$((_mb * 1024 * 1024))" ]; then
        log perf "memcomp: 创建 swapfile $_zmsf (${_mb}MB)"
        # 旧文件可能是别的 SELinux label（swapfile_t），直接覆盖写不进去——先删再建
        rm -f "$_zmsf" 2>/dev/null
        dd if=/dev/zero of="$_zmsf" bs=1M count="$_mb" 2>/dev/null || { log perf "memcomp: swapfile 创建失败"; return 1; }
        chmod 600 "$_zmsf" 2>/dev/null
        mkswap "$_zmsf" >/dev/null 2>&1 || { log perf "memcomp: mkswap 失败"; return 1; }
    fi
    swapon "$_zmsf" 2>/dev/null || { log perf "memcomp: swapon 失败"; return 1; }
    log perf "memcomp: zms swapfile 已挂上 $_zmsf (${_mb}MB)"
    return 0
}

memcomp_zms_swap_down() {
    _zmsf="$MEMCOMP_ZMS_SWAPFILE"
    grep -q "$_zmsf" /proc/swaps 2>/dev/null && swapoff "$_zmsf" 2>/dev/null
    return 0
}
