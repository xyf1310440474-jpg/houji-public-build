#!/system/bin/sh
# 子功能：通用性能调优（8 Gen 3 / SM8650 起手，但全靠节点探测，不写死机型）
#
# 原则：
#   1. 只动「纯参数」节点，不碰 governor / 频率硬锁 —— 那些和 miperf、GameTurbo
#      抢控制权，最后一定打架，越调越卡。
#   2. 每个节点写之前先备份原值，perf_restore 逐条写回，卸载/关闭不留痕。
#   3. 节点不存在就跳过，不报错 —— 换机型/换内核不会炸。
#
# 分三类：UFS I/O、内存/zram、TCP。三类都是「一次写、长期受益」，
# 不需要守护进程，所以挂在 service 阶段跑一次就够。

PERF_ORIG="$STATE/perf_orig.conf"
_PERF_OK=0
_PERF_SKIP=0
_PERF_TOTAL=0

# ---------- 底层 ----------

_perf_rec() {  # 记录原值，只记第一次（重复 apply 不覆盖真实原厂值）
    _p=$1
    [ -f "$PERF_ORIG" ] || : > "$PERF_ORIG" 2>/dev/null
    grep -qF "|$_p|" "$PERF_ORIG" 2>/dev/null && return 0
    # 读不到就不记：记一条空值，restore 时会把空串写回节点，
    # scheduler 这种节点收到空串直接 EINVAL，等于把原厂调度器丢掉。
    if ! _o=$(tr -d '\n' < "$_p" 2>/dev/null); then
        return 0
    fi
    [ -n "$_o" ] || return 0
    printf '|%s|%s\n' "$_p" "$_o" >> "$PERF_ORIG" 2>/dev/null
}

# scheduler 的原值形如 "[mq-deadline] kyber bfq cpq none"，
# 中括号表示当前选中项。直接整串写回去内核只认单个名字，必然失败，
# 必须把中括号里那一项解出来再写。
_perf_sched_orig() {  # <原值串> -> 打印选中项名
    _so=$1
    case "$_so" in
        *"["*"]"*)
            # 用带引号的 "[" / "]" 做字面匹配：不加引号的 *[ 是未闭合的
            # 方括号表达式，dash/busybox ash 下行为未定义，实测解不出来。
            _so=${_so##*"["}
            printf '%s' "${_so%%"]"*}"
            return 0 ;;
    esac
    # 没有中括号（少数内核只列名字）就取第一个词
    printf '%s' "${_so%% *}"
}

_perf_set() {  # <path> <value> [别名]  返回 0=成功或已是目标值
    # 注意变量名：sh 没有局部变量，这里用 _ps_ 前缀避免把调用方的变量踩掉
    _ps_p=$1; _ps_v=$2; _ps_alias=${3:-$1}
    _PERF_TOTAL=$((_PERF_TOTAL + 1))
    if [ ! -e "$_ps_p" ] || [ ! -w "$_ps_p" ]; then
        _PERF_SKIP=$((_PERF_SKIP + 1))
        return 1
    fi
    # 读失败要算「不可用」而不是「写失败」：
    # wbt_lat_usec 这类节点在 wbt 未启用时 open 成功但 read 返回 EINVAL，
    # 以前会先记一条 FAIL，日志里天天刷红，看不出真正的故障。
    # 用 shell 内建 read 读当前值：wbt_lat_usec 这类节点在 wbt 未启用时
    # open 成功但 read 返回 EINVAL——内建 read 立即失败返回（不 fork），
    # 而 `tr -d < 节点` 在 toybox 上对 EINVAL 会挂起不返回，导致「应用全部配置」
    # 卡死在这一个节点上（真机 perf_io 插桩定位）。read 失败即 SKIP。
    if ! IFS= read -r _ps_cur < "$_ps_p" 2>/dev/null; then
        _PERF_SKIP=$((_PERF_SKIP + 1))
        log perf "SKIP $_ps_alias（节点不可读，功能未启用）"
        return 1
    fi
    if [ "$_ps_cur" = "$_ps_v" ]; then
        _PERF_OK=$((_PERF_OK + 1))
        return 0
    fi
    # 顺序不能反：必须先备份当前值，再写入新值。
    # 先写后备份会把「调优后的值」当成原厂值存下来，restore 等于什么都没还原。
    _perf_rec "$_ps_p"
    if printf '%s' "$_ps_v" > "$_ps_p" 2>/dev/null; then
        _PERF_OK=$((_PERF_OK + 1))
        log perf "$_ps_alias: $_ps_cur -> $_ps_v"
        return 0
    fi
    _PERF_SKIP=$((_PERF_SKIP + 1))
    log perf "FAIL $_ps_alias ($_ps_p) <- $_ps_v"
    return 1
}

_perf_set_ge() {  # <path> <value> [别名]  只增不减：当前末值已 >= 目标末值就不动
    # 本机原厂 rmem_max=16M、tcp_rmem 上限=16M、tcp_tw_reuse=2，
    # 而模块写的是 8M / 8M / 1 —— 直接覆盖等于把原厂更好的值改差。
    # 凡是「越大越好」的节点都走这里，只提升、不降低。
    _pg_p=$1; _pg_v=$2; _pg_alias=${3:-$1}
    _PERF_TOTAL=$((_PERF_TOTAL + 1))
    if [ ! -e "$_pg_p" ] || [ ! -w "$_pg_p" ]; then
        _PERF_SKIP=$((_PERF_SKIP + 1))
        return 1
    fi
    if ! _pg_cur=$(tr '\n\t' '  ' < "$_pg_p" 2>/dev/null); then
        _PERF_SKIP=$((_PERF_SKIP + 1))
        log perf "SKIP $_pg_alias（节点不可读）"
        return 1
    fi
    # 多空格压成单空格，再去掉尾随空格，最后取出末位数字比较。
    # 不能用 bash 的 ${var//a/b}：dash 和 busybox ash 都不支持，
    # 会把整段字面量当结果，末值永远取不到。
    # 尾随空格也必须去掉：tr 把结尾换行也换成了空格，
    # 直接 ${x##* } 会取到空串，比较失效变成「无条件覆盖」。
    while :; do
        case "$_pg_cur" in
            *'  '*) _pg_cur=$(printf '%s' "$_pg_cur" | sed 's/  / /g') ;;
            *) break ;;
        esac
    done
    while :; do
        case "$_pg_cur" in
            *' ') _pg_cur=${_pg_cur% } ;;
            *) break ;;
        esac
    done
    _pg_cur_last=${_pg_cur##* }
    _pg_new_last=${_pg_v##* }
    if is_num "$_pg_cur_last" && is_num "$_pg_new_last"; then
        if [ "$_pg_cur_last" -ge "$_pg_new_last" ]; then
            _PERF_OK=$((_PERF_OK + 1))
            log perf "$_pg_alias: 原厂 $_pg_cur_last 已不低于 $_pg_new_last，保持不动"
            return 0
        fi
    fi
    if [ "$_pg_cur" = "$_pg_v" ]; then
        _PERF_OK=$((_PERF_OK + 1))
        return 0
    fi
    _perf_rec "$_pg_p"
    if printf '%s' "$_pg_v" > "$_pg_p" 2>/dev/null; then
        _PERF_OK=$((_PERF_OK + 1))
        log perf "$_pg_alias: $_pg_cur -> $_pg_v"
        return 0
    fi
    _PERF_SKIP=$((_PERF_SKIP + 1))
    log perf "FAIL $_pg_alias ($_pg_p) <- $_pg_v"
    return 1
}

# 主数据盘：跳掉 loop / zram / ram，取第一个可写的 sd* 或 mmcblk*
perf_main_disk() {
    for _d in "$SYS_ROOT/block/sda" "$SYS_ROOT/block/sdb" "$SYS_ROOT/block/sdc" \
              "$SYS_ROOT/block/sdd" "$SYS_ROOT/block/mmcblk0"; do
        [ -d "$_d/queue" ] || continue
        _ro=""; _readf "$_d/ro"; _ro=$_RF
        [ "$_ro" = 1 ] && continue
        printf '%s' "$_d"
        return 0
    done
    return 1
}

# 按本机可用列表挑调度器：UFS 上 none 延迟最低，没有就退 mq-deadline
perf_pick_sched() {
    _avail=$(tr -d '\n' < "$1/queue/scheduler" 2>/dev/null)
    [ -n "$_avail" ] || return 1
    case " $_avail " in
        *"[none]"*|*" none "*) printf 'none'; return 0 ;;
        *"[mq-deadline]"*|*" mq-deadline "*) printf 'mq-deadline'; return 0 ;;
        *"[kyber]"*|*" kyber "*) printf 'kyber'; return 0 ;;
        *"[bfq]"*|*" bfq "*) printf 'bfq'; return 0 ;;
    esac
    return 1
}

# ---------- 三类调优 ----------

perf_io() {
    _dk=$(perf_main_disk) || { log perf "找不到主数据盘，跳过 I/O"; return 0; }
    _q="$_dk/queue"
    log perf "主盘 $_dk"

    # I/O 调度器档位：auto=按原逻辑挑（none 优先）；其它=强制指定（bfq/mq-deadline/kyber/none/adios）
    _io_prof=$(cfg IO_SCHEDULER auto)
    case "$_io_prof" in
        auto) _s=$(perf_pick_sched "$_dk") ;;
        bfq|mq-deadline|kyber|none|adios|cpq) _s="$_io_prof" ;;
        *) log perf "SKIP IO_SCHEDULER（未知档位: $_io_prof，回退 auto）"; _s=$(perf_pick_sched "$_dk") ;;
    esac
    if [ -n "$_s" ]; then
        # 指定档位时必须确认节点真的支持，否则写进去 EINVAL
        _avail=$(tr -d '\n' < "$_q/scheduler" 2>/dev/null)
        case " $_avail " in
            *"$_s"*) _perf_set "$_q/scheduler" "$_s" "scheduler" ;;
            *) log perf "SKIP scheduler=$_s（本机不可用，可用: $_avail）" ;;
        esac
    fi

    # UFS 4.0 顺序读很吃预读；128K 太保守，512K 是移动端常用折中
    _perf_set "$_q/read_ahead_kb" 512 "read_ahead_kb"
    # 队列深度加大，减少高并发下的排队。
    # 但 none 调度器没有自己的队列，nr_requests 由 blk-mq 统一管，写进去
    # 直接 EINVAL（本机实测 63 怎么都改不动）。只有 mq-deadline/bfq/kyber
    # 这类带自有队列的调度器才写，否则记 SKIP 而不是 FAIL。
    case "$_s" in
        none|"")
            _PERF_TOTAL=$((_PERF_TOTAL + 1)); _PERF_SKIP=$((_PERF_SKIP + 1))
            log perf "SKIP nr_requests（scheduler=${_s:-none} 无自有队列，由 blk-mq 管理）" ;;
        *)
            _perf_set "$_q/nr_requests" 128 "nr_requests" ;;
    esac
    # 关掉每个 IO 的统计累加（sda 上每次 IO 都要更新 8 个计数器）
    _perf_set "$_q/iostats" 0 "iostats"
    # 不让块层往熵池喂数据，省一次 hash
    _perf_set "$_q/add_random" 0 "add_random"
    # 完成中断回到发起 CPU，缓存命中更好
    _perf_set "$_q/rq_affinity" 2 "rq_affinity"
    # 允许块层做合并/排序（手机随机写多，合并收益大于遍历开销）
    _perf_set "$_q/nomerges" 0 "nomerges"
    # 明确告诉内核这不是机械盘
    _perf_set "$_q/rotational" 0 "rotational"
    # v1.3: 写延迟目标。本机该节点 read 直接 EINVAL（wbt 未启用），
    # 由 _perf_set 判为 SKIP，不再刷 FAIL。
    _perf_set "$_q/wbt_lat_usec" 2000 "wbt_lat_usec"
}

perf_mem() {
    _pd="$PROC_SYS/vm"
    # 让匿名页更早进内存压缩区（memcomp/zram），减少读回 UFS 的次数。
    # 太大会让 zram 疯狂换页（CPU 打满），130 是实测比较稳的值。
    _perf_set "$_pd/swappiness" 130 "swappiness"
    # zram 是随机读，一次读 2^n 页纯属浪费
    _perf_set "$_pd/page-cluster" 0 "page-cluster"
    # 保住 dentry/inode 缓存：手机应用启动大量 stat，缓存比回收值钱
    _perf_set "$_pd/vfs_cache_pressure" 80 "vfs_cache_pressure"
    # 提前启动回收，避免「内存见底 -> 同步回收 -> 整机卡住」
    _perf_set "$_pd/watermark_scale_factor" 200 "watermark_scale_factor"
    # 脏页回写更早、更平滑，帧率不再被一次性刷盘打断
    _perf_set "$_pd/dirty_background_ratio" 5 "dirty_background_ratio"
    _perf_set "$_pd/dirty_ratio" 20 "dirty_ratio"
    # /proc/vmstat 更新频率减半，省点 CPU（对统计准确性影响可忽略）
    _perf_set "$_pd/stat_interval" 15 "stat_interval"
    # MGLRU min_ttl：service.sh 会先把 lru_gen/enabled 设为 0x3 再调 perf，
    # 若此刻真开着就调 min_ttl（500ms）；关着则跳过并在日志里标明。
    _mgen=$(cat /sys/kernel/mm/lru_gen/enabled 2>/dev/null)
    if [ -n "$_mgen" ] && [ "$_mgen" != "0x0000" ] && [ "$_mgen" != "0" ] && [ "$_mgen" != "0x0" ]; then
        _perf_set "/sys/kernel/mm/lru_gen/min_ttl_ms" 500 "min_ttl_ms"
        log perf "MGLRU 开启中(enabled=$_mgen)，min_ttl=500"
    else
        log perf "MGLRU 未开启(enabled=$_mgen)，跳过 min_ttl"
    fi
}

perf_power() {  # 休眠/唤醒相关（v1.10 新增）
    # 冻结超时：HyperOS 原厂 20 秒，改 1 秒让后台更快进入冻结，省电且加快切换
    [ "$(cfg ENABLE_FREEZE_TUNE 1)" = "1" ] || { log perf "SKIP 冻结超时优化（ENABLE_FREEZE_TUNE=0）"; return 0; }
    _ft=$(cfg FREEZE_TIMEOUT_MS 1000)
    case "$_ft" in ''|*[!0-9]*) log perf "SKIP freeze_timeout（配置非法: $_ft）"; return 0 ;; esac
    # 下限保护：低于 200ms 可能导致正常挂起被误判
    [ "$_ft" -ge 200 ] || { log perf "SKIP freeze_timeout（$_ft < 200ms 不安全）"; return 0; }
    _perf_set "/sys/power/pm_freeze_timeout" "$_ft" "pm_freeze_timeout"
}

perf_f2fs() {  # F2FS 后台 GC 低优先级（v1.10 新增）
    [ "$(cfg ENABLE_F2FS_GC 1)" = "1" ] || { log perf "SKIP F2FS GC 优化（ENABLE_F2FS_GC=0）"; return 0; }
    _n=0
    for _mp in /sys/fs/f2fs/*; do
        [ -d "$_mp" ] || continue
        [ -e "$_mp/gc_idle" ] || continue
        _n=$((_n + 1))
        # gc_idle=1 = 后台 GC 走低成本路径，不抢前台 IO
        _perf_set "$_mp/gc_idle" 1 "gc_idle($(basename "$_mp"))"
        # 无 GC 需求时休眠更久（原厂 300000ms，保持不动除非配置指定）
        _sleep_ms=$(cfg F2FS_GC_SLEEP_MS 0)
        case "$_sleep_ms" in
            ''|*[!0-9]*) ;;
            0) ;;
            *) _perf_set "$_mp/gc_no_gc_sleep_time" "$_sleep_ms" "gc_no_gc_sleep_time($(basename "$_mp"))" ;;
        esac
    done
    [ "$_n" -gt 0 ] && log perf "F2FS GC: 已处理 $_n 个分区" || log perf "SKIP F2FS GC（未找到 f2fs 分区）"
}

perf_net() {
    _pd="$PROC_SYS/net"
    # 优先 BBRv3（内核默认 bbr3），没有 BBR3 再退回 BBR，绝不用模块把内核默认降级
    _avail_cc=$(cat "$_pd/ipv4/tcp_available_congestion_control" 2>/dev/null)
    if printf '%s\n' "$_avail_cc" | grep -qw bbr3; then
        _perf_set "$_pd/ipv4/tcp_congestion_control" bbr3 "tcp_congestion_control"
        _perf_set "$_pd/core/default_qdisc" fq "default_qdisc"
    elif printf '%s\n' "$_avail_cc" | grep -qw bbr; then
        _perf_set "$_pd/ipv4/tcp_congestion_control" bbr "tcp_congestion_control"
        _perf_set "$_pd/core/default_qdisc" fq "default_qdisc"
    else
        log perf "内核无 bbr/bbr3，跳过拥塞控制切换"
    fi
    # 握手时把数据一起带上，首包省一个 RTT
    _perf_set "$_pd/ipv4/tcp_fastopen" 3 "tcp_fastopen"
    # 关键项：息屏/切后台回来时不要重新慢启动，否则要等好几秒才恢复速度
    _perf_set "$_pd/ipv4/tcp_slow_start_after_idle" 0 "tcp_slow_start_after_idle"
    # 路径 MTU 黑洞自动探测，弱网/热点场景少踩坑
    _perf_set "$_pd/ipv4/tcp_mtu_probing" 1 "tcp_mtu_probing"
    # 扩大缓冲区：8M 上限，移动网络高 BDP 场景吞吐明显好于默认。
    # 本机原厂 rmem_max/tcp_rmem 上限已经是 16M，比模块的目标值更大，
    # 直接写会把原厂更好的值改小 —— 所以这几项走「只增不减」。
    _perf_set_ge "$_pd/core/rmem_max" 8388608 "rmem_max"
    _perf_set_ge "$_pd/core/wmem_max" 8388608 "wmem_max"
    _perf_set_ge "$_pd/ipv4/tcp_rmem" "4096 87380 8388608" "tcp_rmem"
    _perf_set_ge "$_pd/ipv4/tcp_wmem" "4096 65536 8388608" "tcp_wmem"
    # 复用 TIME_WAIT 连接，减少频繁建连（本机原厂已是 2=强制复用，只增不减）
    _perf_set_ge "$_pd/ipv4/tcp_tw_reuse" 1 "tcp_tw_reuse"
}

# ---------- 对外 ----------

apply_perf() {
    _PERF_OK=0; _PERF_SKIP=0; _PERF_TOTAL=0
    log perf "==== apply start ===="
    perf_io
    perf_mem
    perf_power
    perf_f2fs
    perf_net
    printf '%s %s\n' "$_PERF_OK" "$_PERF_TOTAL" > "$STATE/.perf_n" 2>/dev/null
    log perf "==== apply done ok=$_PERF_OK skip=$_PERF_SKIP total=$_PERF_TOTAL ===="
    # 一项都没写进去，说明这台机器上没有我们认识的节点
    [ "$_PERF_OK" -gt 0 ]
}

perf_restore() {
    [ -f "$PERF_ORIG" ] || { echo "没有调优备份，无需还原"; return 0; }
    _n=0; _bad=0
    while IFS= read -r _l || [ -n "$_l" ]; do
        case "$_l" in '|'*) ;; *) continue ;; esac
        _rest=${_l#|}
        _p=${_rest%%|*}
        _o=${_rest#*|}
        [ -n "$_p" ] && [ -e "$_p" ] || continue
        # scheduler 要还原成中括号里那一项，不能把整串写回去
        case "$_p" in
            */queue/scheduler) _o=$(_perf_sched_orig "$_o") ;;
        esac
        # 空值不写：写空串会让节点 EINVAL，等于把原厂值搞丢
        [ -n "$_o" ] || continue
        if printf '%s' "$_o" > "$_p" 2>/dev/null; then
            _n=$((_n + 1))
        else
            _bad=$((_bad + 1))
            log perf "restore FAIL $_p <- $_o"
        fi
    done < "$PERF_ORIG"
    rm -f "$PERF_ORIG" "$STATE/.perf_n" 2>/dev/null
    log perf "restored $_n 项，失败 $_bad 项"
    if [ "$_bad" -gt 0 ]; then
        echo "已还原 $_n 项原厂值，$_bad 项写回失败（见 tweaks log perf）"
    else
        echo "已还原 $_n 项原厂值"
    fi
}

perf_status() {
    echo "性能调优:"
    _o=0
    [ -f "$PERF_ORIG" ] && _o=$(grep -c '^|' "$PERF_ORIG" 2>/dev/null)
    printf '  %-22s = %s\n' 已接管节点 "${_o:-0} 项"
    _ok=""; _tot=""
    if [ -r "$STATE/.perf_n" ]; then
        IFS=' ' read -r _ok _tot < "$STATE/.perf_n" 2>/dev/null
    fi
    printf '  %-22s = %s\n' 上次应用 "$(printf '%s/%s' "${_ok:-?}" "${_tot:-?}")"
    _dk=$(perf_main_disk 2>/dev/null)
    [ -n "$_dk" ] && printf '  %-22s = %s\n' 主盘 "$_dk"
    if [ -n "$_dk" ]; then
        _readf "$_dk/queue/scheduler";     printf '  %-22s = %s\n' io_scheduler "$_RF"
        _readf "$_dk/queue/read_ahead_kb"; printf '  %-22s = %s\n' read_ahead "${_RF}KB"
    fi
    _readf "$PROC_SYS/vm/swappiness";                 printf '  %-22s = %s\n' swappiness "$_RF"
    _readf "$PROC_SYS/net/ipv4/tcp_congestion_control"; printf '  %-22s = %s\n' tcp_cc "$_RF"
}
