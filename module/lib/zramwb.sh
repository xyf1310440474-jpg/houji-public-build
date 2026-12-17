#!/system/bin/sh
# 子功能：ZRAM 自动回写守护
# 参考 AOSP mmd/ZramWriteback 安全策略：熄屏 + 低内存 + 每日限额 + 长间隔
# 由 service.sh 按 ENABLE_ZRAM_WB 拉起，或 tweaks feature zramwb 1 即时开

ZB=/sys/block/zram0
ZRAMWB_STATE=/data/adb/houji-tweaks/state
ZRAMWB_LOG_DIR=/mnt/vendor/persist

# 每日预算：4GiB = 1048576 页（每页 4KiB）
ZRAMWB_BUDGET=1048576
# 触发阈值
ZRAMWB_USED_PCT=70          # 内存使用率 > 70%
ZRAMWB_INTERVAL=43200       # 两次回写间隔 >= 12h

_zramwb_log() {
    echo "$(date '+%m-%d %H:%M:%S') $*" >> "$ZRAMWB_LOG_DIR/zram-wb.log" 2>/dev/null
}

# 续期每日预算（开机 + 每 24h）
_zramwb_renew_budget() {
    echo 1 > "$ZB/writeback_limit_enable" 2>/dev/null
    echo "$ZRAMWB_BUDGET" > "$ZB/writeback_limit" 2>/dev/null
    echo "$(date +%Y%m%d)" > "$ZRAMWB_STATE/.zramwb_budget_day" 2>/dev/null
    _zramwb_log "预算续期 $ZRAMWB_BUDGET 页"
}

# 手动立即回写一次（供 tweaks zram wb 命令和 WebUI 按钮调用）
zramwb_run_once() {
    [ -e "$ZB/idle" ] || { log perf "zramwb: 内核不支持回写节点"; return 1; }
    [ -e "$ZRAMWB_STATE" ] || mkdir -p "$ZRAMWB_STATE" 2>/dev/null

    before=$(cat "$ZB/bd_stat" 2>/dev/null | awk '{print $3}')
    _zramwb_log "手动回写开始 bd_before=$before"

    echo all > "$ZB/idle" 2>/dev/null
    sleep 60                          # 被访问的页自动清 idle，只留真冷页
    echo idle > "$ZB/writeback" 2>/dev/null
    sleep 120                         # 等回写完成

    after=$(cat "$ZB/bd_stat" 2>/dev/null | awk '{print $3}')
    date +%s > "$ZRAMWB_STATE/.zramwb_last_ts" 2>/dev/null
    _zramwb_log "手动回写完成 bd $before -> $after (+$((after-before)) 页)"
    log perf "zramwb: 回写 +$((after-before)) 页"
    return 0
}

# 守护循环（由 tweaks __daemon zramwb 调用）
zramwb_daemon() {
    [ -e "$ZB/idle" ] || return 1
    [ -e "$ZRAMWB_STATE" ] || mkdir -p "$ZRAMWB_STATE" 2>/dev/null

    # 开机补一次预算
    today=$(date +%Y%m%d)
    [ "$(cat "$ZRAMWB_STATE/.zramwb_budget_day" 2>/dev/null)" = "$today" ] || _zramwb_renew_budget
    _zramwb_log "=== zramwb 守护启动 ==="

    while true; do
        sleep 600                     # 每 10 分钟检查

        today=$(date +%Y%m%d)
        [ "$(cat "$ZRAMWB_STATE/.zramwb_budget_day" 2>/dev/null)" = "$today" ] || _zramwb_renew_budget

        # 条件1：熄屏（避免前台卡顿）
        wake=$(dumpsys power 2>/dev/null | grep -m1 -o 'mWakefulness=[A-Za-z]*' | cut -d= -f2)
        [ "$wake" = "Asleep" ] || continue

        # 条件2：距上次 >= 12h
        last=$(cat "$ZRAMWB_STATE/.zramwb_last_ts" 2>/dev/null)
        now=$(date +%s)
        if [ -n "$last" ] && [ $((now - last)) -lt "$ZRAMWB_INTERVAL" ]; then continue; fi

        # 条件3：内存使用率 > 阈值
        total=$(grep -m1 MemTotal /proc/meminfo | awk '{print $2}')
        avail=$(grep -m1 MemAvailable /proc/meminfo | awk '{print $2}')
        [ -n "$total" ] && [ -n "$avail" ] && [ "$total" -gt 0 ] || continue
        used_pct=$(( (total - avail) * 100 / total ))
        [ "$used_pct" -lt "$ZRAMWB_USED_PCT" ] && continue

        before=$(cat "$ZB/bd_stat" 2>/dev/null | awk '{print $3}')
        _zramwb_log "自动触发: 熄屏+内存${used_pct}%+间隔OK bd_before=$before"

        echo all > "$ZB/idle" 2>/dev/null
        sleep 60
        echo idle > "$ZB/writeback" 2>/dev/null
        sleep 120

        after=$(cat "$ZB/bd_stat" 2>/dev/null | awk '{print $3}')
        date +%s > "$ZRAMWB_STATE/.zramwb_last_ts" 2>/dev/null
        _zramwb_log "自动回写完成 bd $before -> $after (+$((after-before)) 页)"
    done
}

zramwb_status() {
    echo "=== ZRAM 自动回写 ==="
    echo -n "启用       : "; grep -q 'ENABLE_ZRAM_WB="\?1' /data/adb/houji-tweaks/config.conf 2>/dev/null && echo 1 || echo 0
    echo -n "守护       : "; daemon_alive zramwb && echo running || echo stopped
    echo -n "backing_dev: "; cat "$ZB/backing_dev" 2>/dev/null || echo 无
    echo -n "日预算     : "; cat "$ZB/writeback_limit" 2>/dev/null; echo " 页"
    echo -n "bd_stat    : "; cat "$ZB/bd_stat" 2>/dev/null
    echo "日志: $ZRAMWB_LOG_DIR/zram-wb.log"
}
