#!/system/bin/sh
# 子功能：GPU 场景（kgsl sysfs 接管）
#
# 为什么是 sysfs 而不是内核代码：kgsl 属于高通 msm-kernel + dtb，
# 不在 GKI common 树里，本仓库只拉 kernel/common，改不到源码。
# 但 kgsl 暴露的运行时节点足够做「游戏抬地板 / 退出恢复 / 温控联动」。
#
# 关键坑：miperf / GameTurbo / opgs_daemon 会主动覆盖这些节点，
# 所以必须「写一次 + 定期只读校验 + 偏离才重写」，否则等于没写。

K=${HOUJI_KGSL:-/sys/class/kgsl/kgsl-3d0}
# /proc 根路径可注入，离线测试才能伪造 cgroup
PROC=${HOUJI_PROC:-${PROC_ROOT:-/proc}}

gpu_present() { [ -d "$K" ]; }

# 频率表节点在不同内核/平台上不止一个叫法，只认一个会在别的机型上直接读空。
# 按优先级探测，命中后把路径记到 state，方便在 UI / status 里核对到底读的是谁。
_GAN=""
_GAN_OK=0
# 结果写全局 _GAN，不 printf 输出 —— 调用方一律用 $(...) 的话，
# 命令替换会 fork 子 shell，内存缓存也跟着丢，等于白做。
gpu_avail_node() {
    if [ "$_GAN_OK" = 1 ] && [ -n "$_GAN" ]; then return 0; fi
    # 缓存里带上 kgsl 根路径，换了节点目录（或离线测试换了 HOUJI_KGSL）
    # 就不会误用上一条路径。
    _c=""
    [ -r "$STATE/gpu_avail_node" ] && IFS= read -r _c < "$STATE/gpu_avail_node" 2>/dev/null
    case "$_c" in
        "$K|"*)
            _cp=${_c#*|}
            if [ -r "$_cp" ]; then
                _GAN=$_cp; _GAN_OK=1
                return 0
            fi ;;
    esac

    for _p in \
        "$K/devfreq/available_frequencies" \
        "$K/gpu_available_frequencies" \
        "$K/available_frequencies" \
        "/sys/class/devfreq/kgsl-3d0/available_frequencies"
    do
        [ -r "$_p" ] || continue
        if tr -s ' \t\n' '\n' < "$_p" 2>/dev/null | grep -qE '^[0-9]{8,}$'; then
            printf '%s|%s\n' "$K" "$_p" > "$STATE/gpu_avail_node" 2>/dev/null
            _GAN=$_p; _GAN_OK=1
            return 0
        fi
    done
    # 兜底：devfreq 下任何 gpu 相关设备的频率表
    for _d in /sys/class/devfreq/*; do
        case "${_d##*/}" in
            *kgsl*|*adreno*|*gpu*|*GPU*) ;;
            *) continue ;;
        esac
        _p="$_d/available_frequencies"
        [ -r "$_p" ] || continue
        if tr -s ' \t\n' '\n' < "$_p" 2>/dev/null | grep -qE '^[0-9]{8,}$'; then
            printf '%s|%s\n' "$K" "$_p" > "$STATE/gpu_avail_node" 2>/dev/null
            _GAN=$_p; _GAN_OK=1
            return 0
        fi
    done
    return 1
}

# 输出 "档位 频率Hz"，档位 0 = 最高频。
#
# 必须按频率降序重排再编号：kgsl 的 pwrlevel 语义是 0=最高性能档，
# 而 available_frequencies 的原始顺序在不同内核里有升序也有降序，
# 直接拿行号当档位，在升序的机器上会把「地板」写反成最低频。
#
# 结果按「频率表内容长度」缓存：同一台机器开机后频率表不会变，
# 没必要每次 tr|grep|sort|awk 起四个进程。内容变了长度就变，自然失效。
# 内存缓存：一次进程内只解析一遍频率表。
# 原来 gpu_status 里 avail_count / max_mhz / auto_floor 各调一次 gpu_levels，
# 每次都 cat 一遍缓存文件 —— 3 次 fork。su 通道下每次 fork 20~50ms，
# 光这三处就是 150ms。解析结果缓存进 _GLV（纯变量，零 fork）。
_GLV=""
_GLV_OK=0
gpu_levels() {
    if [ "$_GLV_OK" = 1 ] && [ -n "$_GLV" ]; then return 0; fi
    gpu_avail_node || return 1
    _node=$_GAN
    [ -n "$_node" ] || return 1
    _raw=""
    read -r _raw < "$_node" 2>/dev/null
    _cf="$STATE/.lv.${K##*/}.${#_raw}"
    if [ -s "$_cf" ]; then
        _GLV=""; _GLV_OK=1
        while IFS= read -r _gl; do
            [ -n "$_gl" ] || continue
            if [ -n "$_GLV" ]; then _GLV="$_GLV
$_gl"; else _GLV="$_gl"; fi
        done < "$_cf"
        return 0
    fi
    tr -s ' \t\n' '\n' < "$_node" 2>/dev/null |
        grep -E '^[0-9]{8,}$' | sort -rn |
        awk '{printf "%d %s\n", NR-1, $1}' > "$_cf.tmp" 2>/dev/null
    if [ ! -s "$_cf.tmp" ]; then
        rm -f "$_cf.tmp" 2>/dev/null
        return 1
    fi
    mv -f "$_cf.tmp" "$_cf" 2>/dev/null
    # 清掉旧尺寸的缓存，避免 state 目录越攒越多
    for _old in "$STATE"/.lv.*; do
        [ "$_old" = "$_cf" ] || rm -f "$_old" 2>/dev/null
    done
    _GLV=""; _GLV_OK=1
    while IFS= read -r _gl; do
        [ -n "$_gl" ] || continue
        if [ -n "$_GLV" ]; then _GLV="$_GLV
$_gl"; else _GLV="$_gl"; fi
    done < "$_cf"
}

_GCNT=""
gpu_avail_count() {
    # 数行数不落盘也不 fork：gpu_levels 结果在 _GLV 里。结果放 _GCNT。
    _GCNT=""
    gpu_levels >/dev/null 2>&1 || return 1
    [ -n "$_GLV" ] || return 1
    _gc=0
    while IFS= read -r _gl; do
        [ -n "$_gl" ] && _gc=$((_gc + 1))
    done <<EOF
$_GLV
EOF
    _GCNT=$_gc
    return 0
}

_GMHZ=""
gpu_max_mhz() {
    _GMHZ=""
    gpu_levels >/dev/null 2>&1 || return 1
    [ -n "$_GLV" ] || return 1
    # _GLV 是多行「档号 频率Hz」，最高频在第一行（档位0）。
    # 旧写法 ${_GLV#* }/${_GLV%% *} 会把换行带进去，is_num 失败 -> max_mhz=null -> UI 显示 "?"
    _first=${_GLV%%$'\n'*}
    _h=${_first##* }
    if is_num "$_h" && [ "$_h" -gt 0 ]; then _GMHZ=$(( _h / 1000000 )); return 0; fi
    return 1
}

# 自动地板：取本机最高档的 70%，落到最接近的真实档位。
# 这样不依赖任何硬编码数字，换机型/换内核都跟着频率表走。
_GAUTO=""
gpu_auto_floor_mhz() {
    _GAUTO=""
    # 走内存缓存 _GLV，不再落盘 + head + cut（那是 3 次 fork）
    gpu_levels >/dev/null 2>&1 || return 1
    [ -n "$_GLV" ] || return 1
    _first=${_GLV%%$'\n'*}
    _top=${_first##* }
    is_num "$_top" || return 1
    _t=$(( _top * 70 / 100 ))
    _bt=0; _bd=-1
    while IFS= read -r _gl; do
        [ -n "$_gl" ] || continue
        _f=${_gl#* }
        is_num "$_f" || continue
        _d=$(( _f - _t )); [ "$_d" -lt 0 ] && _d=$(( -_d ))
        if [ "$_bd" -lt 0 ] || [ "$_d" -lt "$_bd" ]; then _bd=$_d; _bt=$_f; fi
    done <<EOF
$_GLV
EOF
    if [ "$_bt" -gt 0 ]; then _GAUTO=$(( _bt / 1000000 )); return 0; fi
    return 1
}

gpu_snapshot() {  # 只备份一次原始值，供恢复与卸载使用
    [ -f "$STATE/gpu_orig.conf" ] && return 0
    {
        node_get "$K/min_pwrlevel";      printf 'MIN=%s\n'  "$_NG"
        node_get "$K/max_pwrlevel";      printf 'MAX=%s\n'  "$_NG"
        node_get "$K/idle_timer";        printf 'IDLE=%s\n' "$_NG"
        node_get "$K/devfreq/governor";  printf 'GOV=%s\n'  "$_NG"
        node_get "$K/devfreq/min_freq";  printf 'FMIN=%s\n' "$_NG"
        node_get "$K/devfreq/max_freq";  printf 'FMAX=%s\n' "$_NG"
        # v1.3 新增节点的原值（可写才记，空值跳过）
        for _n in adrenoboost force_bus_on force_clk_on; do
            [ -f "$K/$_n" ] || continue
            node_get "$K/$_n"; printf 'V13_%s=%s\n' "$_n" "$_NG"
        done
    } > "$STATE/gpu_orig.conf" 2>/dev/null
}

# 读不到频率表时必须返回失败，不能返回 0。
# 返回 0 会被当成「档位 0」，而档位 0 在 kgsl 里是最高频——等于误把 GPU 锁最高频。
# 下面三个都直接吃内存里的 _GLV，不再落盘再 cat/tail/cut。
# 落盘版每次是 write + tail + cut = 3 个进程，su 通道下 50ms 起。
gpu_level_of_mhz() {  # MHz -> 最接近的档位号
    is_num "${1:-}" || return 1
    _t=$(( $1 * 1000000 )); _lv=""; _bd=-1
    gpu_levels || return 1
    [ -n "$_GLV" ] || return 1
    while IFS= read -r _gl; do
        [ -n "$_gl" ] || continue
        _i=${_gl%% *}; _f=${_gl#* }
        is_num "$_f" || continue
        _d=$(( _f - _t )); [ "$_d" -lt 0 ] && _d=$(( -_d ))
        if [ "$_bd" -lt 0 ] || [ "$_d" -lt "$_bd" ]; then _bd=$_d; _lv=$_i; fi
    done <<EOF
$_GLV
EOF
    [ -n "$_lv" ] || return 1
    echo "$_lv"
}

gpu_max_level() {
    gpu_levels || return 1
    [ -n "$_GLV" ] || return 1
    # 最后一行的第一个字段
    _last=""
    while IFS= read -r _gl; do [ -n "$_gl" ] && _last=$_gl; done <<EOF
$_GLV
EOF
    [ -n "$_last" ] || return 1
    printf '%s' "${_last%% *}"
}

gpu_freq_of_level() {
    gpu_levels || return 1
    [ -n "$_GLV" ] || return 1
    while IFS= read -r _gl; do
        [ -n "$_gl" ] || continue
        _i=${_gl%% *}; _f=${_gl#* }
        [ "$_i" = "$1" ] && { printf '%s' "$_f"; return 0; }
    done <<EOF
$_GLV
EOF
    return 1
}

gpu_ceiling() {
    _GC=""
    [ -r "$STATE/thermal_ceiling" ] && IFS= read -r _GC < "$STATE/thermal_ceiling" 2>/dev/null
    # 系统热管理也会压 GPU 上限：kgsl thermal_pwrlevel > 0 时表示当前封顶档位
    # （0=最高性能档，数值越大频率越低）。系统压得比本模块更狠时以系统为准，
    # 否则守护以为 700MHz 地板生效了，实际被系统热控压在 520MHz 却不知道。
    _tp=""; _readf "$K/thermal_pwrlevel"; _tp=$_RF
    if is_num "$_tp" && [ "$_tp" -gt 0 ]; then
        if ! is_num "$_GC" || [ "$_tp" -gt "$_GC" ]; then
            _GC=$_tp
        fi
    fi
    return 0
}

gpu_set_floor_mhz() {  # <MHz>；传 0 表示按本机频率表自动取
    gpu_present || { log gpu "no kgsl node"; return 1; }

    _req=${1:-0}
    if ! is_num "$_req" || [ "$_req" -le 0 ]; then
        gpu_auto_floor_mhz; _req=$_GAUTO
        if ! is_num "$_req" || [ "$_req" -le 0 ]; then
            log gpu "读不到本机频率表，拒绝设置地板（避免误锁最高频）"
            return 1
        fi
        log gpu "floor=auto -> ${_req}MHz（本机最高档的 70%）"
    fi

    _lv=$(gpu_level_of_mhz "$_req") || {
        log gpu "频率表不可用，拒绝设置地板"
        return 1
    }

    gpu_ceiling; _c=$_GC
    if is_num "$_c" && [ "$_lv" -lt "$_c" ]; then
        log gpu "floor ${_req}MHz -> level $_lv 被温控压到 $_c"
        _lv=$_c
    fi
    _hz=$(gpu_freq_of_level "$_lv")
    node_set "$K/min_pwrlevel" "$_lv"
    [ -n "$_hz" ] && node_set "$K/devfreq/min_freq" "$_hz"
    [ -e /sys/kernel/gpu/gpu_min_clock ] && [ -n "$_hz" ] &&
        node_set /sys/kernel/gpu/gpu_min_clock "$((_hz / 1000000))"
    # v1.3: 游戏内抬高 idle_timer（实测本机 80 可写），减少 GPU 掉档抖动；
    # gpu_restore 会用备份的 IDLE 原值恢复。目标值来自 conf，默认 120ms。
    _idt=$(cfg GPU_IDLE_TIMER_MS 120)
    if is_num "$_idt" && [ "$_idt" -gt 0 ] && [ -f "$K/idle_timer" ]; then
        node_set "$K/idle_timer" "$_idt"
        log gpu "v1.3 idle_timer -> $_idt (游戏内)"
    fi
    # v1.3 探测式：adrenoboost / force_bus_on / force_clk_on 在部分内核不存在或只读，
    # 存在且可写才动；否则只记日志，不影响主流程。
    for _nv in "adrenoboost:1" "force_bus_on:1" "force_clk_on:1"; do
        _n=${_nv%%:*}; _val=${_nv##*:}
        _f="$K/$_n"; [ -f "$_f" ] || { log gpu "v1.3 $_n 不存在，跳过"; continue; }
        if ! ( echo "$_val" > "$_f" 2>/dev/null ); then
            log gpu "v1.3 $_n 只读，跳过"
            continue
        fi
        log gpu "v1.3 $_n -> $_val"
    done
    echo "$_lv" > "$STATE/gpu_floor_lv" 2>/dev/null
    log gpu "set floor ${_req}MHz level=$_lv hz=$_hz"
    return 0
}

# 自适应地板：按 GPU 实时占用率在频率表范围内动态选档（闭环，带迟滞）。
# busy 高 -> 靠近最高档(防掉帧)，busy 低 -> 靠近最低档(省电)。
# 阈值/比例来自 conf，默认：低 30%、高 85%，目标比例 25%~90%。
# 迟滞：新档与当前档差 < 2 不写，避免抖动；每轮最多调 2 档。
# CPU 利用率采样（读 /proc/stat 两次差分；守护每轮间隔天然满足）。
# 结果放全局 _CPUUSE（0-100）。上次快照存 $STATE/.cpu_stat。
_cpu_sample() {
    _CPUUSE=-1
    IFS= read -r _cl < /proc/stat 2>/dev/null || return 1
    case "$_cl" in cpu\ *) ;; *) return 1 ;; esac
    set -- $_cl
    # $2=user $3=nice $4=system $5=idle $6=iowait $7=irq $8=softirq $9=steal
    _cs_active=$(( ${2:-0} + ${3:-0} + ${4:-0} + ${7:-0} + ${8:-0} + ${9:-0} ))
    _cs_idle=$(( ${5:-0} + ${6:-0} ))
    _cs_total=$(( _cs_active + _cs_idle ))
    _pa=""; _pi=""; _pt=""
    [ -r "$STATE/.cpu_stat" ] && IFS=' ' read -r _pa _pi _pt < "$STATE/.cpu_stat" 2>/dev/null
    if is_num "$_pt" && [ "$_pt" -gt 0 ] && [ "$_cs_total" -gt "$_pt" ]; then
        _da=$(( _cs_active - _pa )); _dt=$(( _cs_total - _pt ))
        [ "$_dt" -gt 0 ] && _CPUUSE=$(( _da * 100 / _dt ))
    fi
    printf '%s %s %s' "$_cs_active" "$_cs_idle" "$_cs_total" > "$STATE/.cpu_stat" 2>/dev/null
    return 0
}

# GPU 温度（读 gpuss-* 最大值，单位毫度 -> 度）。结果放 _GPUTEMP。
_gpu_temp_c() {
    _GPUTEMP=-1
    _mx=0
    for _zd in /sys/class/thermal/thermal_zone*; do
        [ -r "$_zd/type" ] || continue
        IFS= read -r _zt < "$_zd/type" 2>/dev/null || continue
        case "$_zt" in gpuss-*) ;; *) continue ;; esac
        IFS= read -r _tv < "$_zd/temp" 2>/dev/null || continue
        is_num "$_tv" || continue
        [ "$_tv" -gt "$_mx" ] && _mx=$_tv
    done
    [ "$_mx" -gt 0 ] && _GPUTEMP=$(( _mx / 1000 ))
    return 0
}

gpu_adaptive_floor() {
    gpu_present || { log gpu "adaptive: no kgsl node"; return 1; }
    _lo=$(cfg GPU_ADAPT_LO 30); is_num "$_lo" || _lo=30
    _hi=$(cfg GPU_ADAPT_HI 85); is_num "$_hi" || _hi=85
    [ "$_hi" -le "$_lo" ] && _hi=$((_lo + 10))
    _rlo=$(cfg GPU_ADAPT_RATIO_LO 25); is_num "$_rlo" || _rlo=25
    _rhi=$(cfg GPU_ADAPT_RATIO_HI 90); is_num "$_rhi" || _rhi=90
    _up_hold=$(cfg GPU_ADAPT_UP_HOLD 1); is_num "$_up_hold" || _up_hold=1
    _dn_hold=$(cfg GPU_ADAPT_DN_HOLD 3); is_num "$_dn_hold" || _dn_hold=3
    _tempmax=$(cfg GPU_ADAPT_TEMPMAX 80); is_num "$_tempmax" || _tempmax=80

    # --- 信号采集 ---
    # GPU busy（内建 read）
    _busy=""
    IFS= read -r _busy < "$K/gpu_busy_percentage" 2>/dev/null || _busy=""
    _busy=${_busy%%%}; _busy=${_busy// /}
    is_num "$_busy" || _busy=0
    # CPU 利用率（/proc/stat 差分）
    _cpu_sample; _cpu=$_CPUUSE; is_num "$_cpu" || _cpu=0

    # --- 平滑（blend：新0.6 + 旧0.4），存 state ---
    _sg=""; _sc=""
    [ -r "$STATE/.adaptive_sig" ] && IFS=' ' read -r _sg _sc < "$STATE/.adaptive_sig" 2>/dev/null
    is_num "$_sg" || _sg=$_busy
    is_num "$_sc" || _sc=$_cpu
    _sg=$(( (_busy * 6 + _sg * 4) / 10 ))
    _sc=$(( (_cpu * 6 + _sc * 4) / 10 ))
    printf '%s %s' "$_sg" "$_sc" > "$STATE/.adaptive_sig" 2>/dev/null

    # --- 融合 score：GPU 0.6 + CPU 0.4（映射到 0-100）---
    _score=$(( _sg * 6 / 10 + _sc * 4 / 10 ))

    gpu_avail_count; _cnt=$_GCNT
    is_num "$_cnt" || { log gpu "adaptive: 频率表不可用"; return 1; }
    [ "$_cnt" -ge 2 ] || { log gpu "adaptive: 档数<2"; return 1; }
    _maxidx=$((_cnt - 1))

    # score -> 比例 -> 目标档（score 越高 level 越小越靠高频）
    if [ "$_score" -le "$_lo" ]; then
        _pr=$_rlo
    elif [ "$_score" -ge "$_hi" ]; then
        _pr=$_rhi
    else
        _pr=$(( _rlo + (_score - _lo) * (_rhi - _rlo) / (_hi - _lo) ))
    fi
    [ "$_pr" -gt 100 ] && _pr=100
    _tgt=$(( (100 - _pr) * _maxidx / 100 ))

    # 温控 ceiling 约束（kgsl thermal_pwrlevel）
    gpu_ceiling; _c=$_GC
    if is_num "$_c" && [ "$_tgt" -lt "$_c" ]; then _tgt=$_c; fi
    # 温度硬保护：GPU 温度超阈值强制降档（往低频，level 变大）
    _gpu_temp_c; _t=$_GPUTEMP
    if is_num "$_t" && [ "$_t" -ge "$_tempmax" ] && [ "$_tgt" -lt "$_maxidx" ]; then
        _tgt=$((_tgt + 1)); [ "$_tgt" -gt "$_maxidx" ] && _tgt=$_maxidx
        _temp_hot=1
    else
        _temp_hot=0
    fi

    _cur=""
    IFS= read -r _cur < "$K/min_pwrlevel" 2>/dev/null || _cur=""
    is_num "$_cur" || _cur=$_maxidx

    _last=""; _n=0
    [ -r "$STATE/.adaptive_tgt" ] && IFS=' ' read -r _last _n < "$STATE/.adaptive_tgt" 2>/dev/null
    if [ "$_tgt" = "$_cur" ]; then
        printf '%s 0' "$_tgt" > "$STATE/.adaptive_tgt" 2>/dev/null
        return 0
    fi
    if [ "$_tgt" = "$_last" ]; then _n=$((_n + 1)); else _n=1; fi
    printf '%s %s' "$_tgt" "$_n" > "$STATE/.adaptive_tgt" 2>/dev/null

    # 分时防抖：升档(往高频,tgt<cur)快、降档(往低频,tgt>cur)慢；温度强制时跳过等待
    if [ "$_tgt" -lt "$_cur" ]; then
        _need=$_up_hold
    else
        _need=$_dn_hold
    fi
    if [ "$_temp_hot" = 1 ]; then _need=1; fi
    [ "$_n" -lt "$_need" ] && return 0

    # 执行：一次到位，每轮最多移动 2 档
    if [ "$_tgt" -lt "$_cur" ]; then
        _new=$((_cur - 2)); [ "$_new" -lt "$_tgt" ] && _new=$_tgt
    else
        _new=$((_cur + 2)); [ "$_new" -gt "$_tgt" ] && _new=$_tgt
    fi
    _hz=$(gpu_freq_of_level "$_new")
    node_set "$K/min_pwrlevel" "$_new"
    [ -n "$_hz" ] && node_set "$K/devfreq/min_freq" "$_hz"
    [ -e /sys/kernel/gpu/gpu_min_clock ] && [ -n "$_hz" ] &&
        node_set /sys/kernel/gpu/gpu_min_clock "$((_hz / 1000000))"
    echo "$_new" > "$STATE/gpu_floor_lv" 2>/dev/null
    printf '%s 0' "$_tgt" > "$STATE/.adaptive_tgt" 2>/dev/null
    log gpu "adaptive gpu=${_sg}% cpu=${_sc}% score=${_score} pr=${_pr}% temp=${_t}C hot=${_temp_hot} hold=${_n} level ${_cur}->${_new} (${_hz}Hz)"
    return 0
}

gpu_hold() {  # 只读校验，被系统改回去才重写
    [ -f "$STATE/gpu_floor_lv" ] || return 0
    _readf "$STATE/gpu_floor_lv"; _want=$_RF
    is_num "$_want" || return 0

    # 温控下调时不抢回高频：以 ceiling 为准（含系统 kgsl thermal_pwrlevel）
    gpu_ceiling; _c=$_GC
    if is_num "$_c" && [ "$_want" -lt "$_c" ]; then
        _want=$_c
        echo "$_want" > "$STATE/gpu_floor_lv" 2>/dev/null
    fi

    _now=""
    _readf "$K/min_pwrlevel"; _now=$_RF
    if [ "$_now" != "$_want" ]; then
        node_set "$K/min_pwrlevel" "$_want"
        _hz=$(gpu_freq_of_level "$_want")
        [ -n "$_hz" ] && node_set "$K/devfreq/min_freq" "$_hz"
        log gpu "hold: min_pwrlevel $_now -> $_want"
    fi

    # 上限护栏：原厂游戏栈可能把上限拉低，别让它把频率压制到地板以下
    _max0=""; _maxn=""
    while IFS='=' read -r _k _v; do
        case "$_k" in
            MAX) _max0=$_v ;;
        esac
    done < "$STATE/gpu_orig.conf" 2>/dev/null
    _readf "$K/max_pwrlevel"; _maxn=$_RF
    if is_num "$_max0" && is_num "$_maxn" && [ "$_maxn" -gt "$_max0" ]; then
        node_set "$K/max_pwrlevel" "$_max0"
        log gpu "hold: max_pwrlevel $_maxn -> $_max0"
    fi
}

gpu_restore() {
    [ -f "$STATE/gpu_orig.conf" ] || return 0
    _o_min=$(sed -n 's/^MIN=//p'  "$STATE/gpu_orig.conf" 2>/dev/null)
    _o_max=$(sed -n 's/^MAX=//p'  "$STATE/gpu_orig.conf" 2>/dev/null)
    _o_idle=$(sed -n 's/^IDLE=//p' "$STATE/gpu_orig.conf" 2>/dev/null)
    _o_gov=$(sed -n 's/^GOV=//p'  "$STATE/gpu_orig.conf" 2>/dev/null)
    _o_fmin=$(sed -n 's/^FMIN=//p' "$STATE/gpu_orig.conf" 2>/dev/null)
    _o_fmax=$(sed -n 's/^FMAX=//p' "$STATE/gpu_orig.conf" 2>/dev/null)
    is_num "$_o_min"  && node_set "$K/min_pwrlevel" "$_o_min"
    is_num "$_o_max"  && node_set "$K/max_pwrlevel" "$_o_max"
    is_num "$_o_idle" && node_set "$K/idle_timer" "$_o_idle"
    is_num "$_o_fmin" && node_set "$K/devfreq/min_freq" "$_o_fmin"
    is_num "$_o_fmax" && node_set "$K/devfreq/max_freq" "$_o_fmax"
    [ -n "$_o_gov" ]  && node_set "$K/devfreq/governor" "$_o_gov"
    # v1.3 恢复新增节点原值
    for _n in adrenoboost force_bus_on force_clk_on; do
        _ov=$(sed -n "s/^V13_$_n=//p" "$STATE/gpu_orig.conf" 2>/dev/null)
        is_num "$_ov" && [ -f "$K/$_n" ] && node_set "$K/$_n" "$_ov"
    done
    rm -f "$STATE/gpu_floor_lv" "$STATE/thermal_ceiling" 2>/dev/null
    log gpu "restored (min=$_o_min max=$_o_max idle=$_o_idle gov=$_o_gov)"
}

foreground_pkg() {
    _p=$(dumpsys activity activities 2>/dev/null |
         grep -m1 -E 'mResumedActivity|topResumedActivity' |
         sed -n 's/.*u0 \([A-Za-z0-9._]*\)\/.*/\1/p')
    [ -n "$_p" ] && { printf '%s' "$_p"; return 0; }
    _p=$(dumpsys window 2>/dev/null | grep -m1 'mCurrentFocus' |
         sed -n 's/.*u0 \([A-Za-z0-9._]*\)\/.*/\1/p')
    printf '%s' "$_p"
}

# 前台判断的轻量版 —— 这一段是整机流畅度的关键。
#
# 原来每轮都跑 `dumpsys activity activities`：那是几 MB 文本、要 system_server
# 把全部 ActivityRecord 序列化一遍，手机上单次 200ms~2s，还 3 秒来一次，
# 打开模块之后整台机器都跟着卡。改成「pidof + 读 /proc/<pid>/cgroup」：
# 游戏在前台时进程一定落在 top-app / foreground cgroup，读两个小文件就够了。
pkg_is_foreground() {
    [ -n "${1:-}" ] || return 1
    for _pid in $(pidof "$1" 2>/dev/null); do
        [ -r "$PROC/$_pid/cgroup" ] || continue
        if grep -qE '/(top-app|foreground)([[:space:]]|$)' "$PROC/$_pid/cgroup" 2>/dev/null; then
            return 0
        fi
    done
    return 1
}

# 配置里任意一个游戏包在前台就算在游戏里
# 用 case 切字符串而不是 IFS=, 拆分：改 IFS 会连带影响里面 $(pidof) 的词分割
any_game_foreground() {
    _rest=$(cfg GPU_GAME_PKGS '')
    # 合并 threads.conf「游戏段」包名（与线程优化共用一份名单，无需手动填 GPU_GAME_PKGS）
    _tconf=/data/adb/houji-tweaks/threads.conf
    if [ -r "$_tconf" ]; then
        _ing=0
        while IFS= read -r _tl || [ -n "$_tl" ]; do
            case "$_tl" in
                *'游戏'*) _ing=1; continue ;;
                *'日用'*) _ing=0; continue ;;
                \#*) continue ;;
            esac
            [ "$_ing" = 1 ] || continue
            _tp=${_tl%%:*}
            case "$_tp" in ''|\#*) continue ;; esac
            case ",$_rest," in *",$_tp,"*) continue ;; esac
            [ -z "$_rest" ] && _rest=$_tp || _rest="$_rest,$_tp"
        done < "$_tconf"
    fi
    [ -n "$_rest" ] || return 1
    while [ -n "$_rest" ]; do
        case "$_rest" in
            *,*) _g=${_rest%%,*}; _rest=${_rest#*,} ;;
            *)   _g=$_rest; _rest= ;;
        esac
        [ -n "$_g" ] && pkg_is_foreground "$_g" && return 0
    done
    return 1
}

is_game_pkg() {
    [ -n "$1" ] || return 1
    case ",$(cfg GPU_GAME_PKGS '')," in
        *",$1,"*) return 0 ;;
    esac
    return 1
}

gpu_daemon() {
    gpu_present || { log gpu "no kgsl node, daemon exit"; return 1; }

    _other=$(gpu_conflict)
    if [ -n "$_other" ]; then
        log gpu "检测到其它 GPU 模块 [$_other]，本模块 GPU 部分自动让位"
        return 1
    fi

    gpu_snapshot
    _poll=$(cfg GPU_POLL_SEC 3); is_num "$_poll" || _poll=3
    [ "$_poll" -lt 2 ] && _poll=2
    _delay=$(cfg GPU_RESTORE_DELAY 8); is_num "$_delay" || _delay=8
    # 游戏外不需要盯这么紧：没有游戏进程在跑，kgsl 上根本没我们的地板，
    # 低频轮询就能覆盖「用户刚打开游戏」这一瞬间，整机开销几乎为零。
    _idle_poll=$(cfg GPU_IDLE_POLL_SEC 10); is_num "$_idle_poll" || _idle_poll=10
    [ "$_idle_poll" -lt "$_poll" ] && _idle_poll=$_poll

    # 地板为 adaptive 时进入闭环自适应模式（按 GPU busy 动态调档）
    _adaptive=0
    _floor=$(cfg GPU_GAME_FLOOR_MHZ 0)
    if [ "$_floor" = adaptive ]; then
        _adaptive=1
        gpu_adaptive_floor >/dev/null 2>&1   # 首轮先按当前 busy 设一次
        log gpu "floor=ADAPTIVE (busy闭环, lo=$(cfg GPU_ADAPT_LO 30)% hi=$(cfg GPU_ADAPT_HI 85)%)"
    elif ! is_num "$_floor" || [ "$_floor" -le 0 ]; then
        gpu_auto_floor_mhz; _auto=$_GAUTO
        if is_num "$_auto" && [ "$_auto" -gt 0 ]; then
            _floor=$_auto
            gpu_max_mhz; log gpu "floor=auto -> ${_floor}MHz（本机最高档 ${_GMHZ}MHz 的 70%）"
        else
            _floor=700
            log gpu "WARN 读不到本机频率表，回退 700MHz"
        fi
    fi

    _st=idle; _idle=0
    log gpu "daemon start poll=${_poll}s idle_poll=${_idle_poll}s floor=${_floor}MHz delay=${_delay}s"
    while :; do
        if any_game_foreground; then
            _idle=0
            if [ "$_st" != game ]; then
                [ "$_adaptive" = 1 ] || gpu_set_floor_mhz "$_floor"
                # CPU 绑核由 freq 模块按档位管理，BORE 不随游戏切档（已无自定义档）
                _st=game
                log gpu "enter game"
            fi
            if [ "$_adaptive" = 1 ]; then
                gpu_adaptive_floor
            else
                gpu_hold
            fi
            sleep "$_poll"
        elif [ "$_st" = game ]; then
            _idle=$((_idle + _poll))
            if [ "$_idle" -ge "$_delay" ]; then
                gpu_restore
                # 不再重复下发 BORE/cpuset：BORE 由 post-fs-data 按档位写一次，
                # CPU 绑核由 freq 模块按档位管理，GPU 守护只管 kgsl 频率。
                _st=idle; _idle=0
                log gpu "exit game"
            fi
            sleep "$_poll"
        else
            if screen_is_on; then sleep "$_idle_poll"; else sleep 30; fi
        fi
    done
}

gpu_status() {
    if ! gpu_present; then echo "GPU: 无 kgsl 节点"; return 1; fi
    echo "GPU (kgsl-3d0):"
    # 每处 $(...) 都是一次 fork。su 通道下 fork 要 17~50ms，
    # 这个函数原来 15 处命令替换 = 1.4 秒（真机实测），
    # WebUI 4 秒一轮轮询就全靠这些 fork 拖着。
    # 现在先把值全部读进变量，再一次性打印，只剩 gpu_levels 内部必需的那几次。
    gpu_avail_node 2>/dev/null; _gs_avn=$_GAN; [ -n "$_gs_avn" ] || _gs_avn="未找到"
    gpu_avail_count 2>/dev/null; _gs_lvc=${_GCNT:-0}
    gpu_max_mhz 2>/dev/null;    _gs_max=${_GMHZ:-?}
    gpu_auto_floor_mhz 2>/dev/null; _gs_aut=${_GAUTO:-?}
    node_get "$K/min_pwrlevel";     _gs_minp=$_NG
    node_get "$K/max_pwrlevel";     _gs_maxp=$_NG
    node_get "$K/devfreq/cur_freq"; _gs_cur=$_NG
    node_get "$K/devfreq/min_freq"; _gs_fmin=$_NG
    node_get "$K/devfreq/max_freq"; _gs_fmax=$_NG
    node_get "$K/devfreq/governor"; _gs_gov=$_NG
    node_get "$K/gpu_busy_percentage"; _gs_busy=$_NG
    node_get "$K/idle_timer";       _gs_idle=$_NG
    node_get "$STATE/gpu_floor_lv"; _gs_flv=$_NG; [ -n "$_gs_flv" ] || _gs_flv=none
    gpu_ceiling; _gs_ceil=$_GC
    if daemon_alive gpu; then _gs_dmn=running; else _gs_dmn=stopped; fi
    printf '  %-22s = %s\n' avail_node   "$_gs_avn"
    printf '  %-22s = %s 档\n' avail_levels "$_gs_lvc"
    printf '  %-22s = %s\n' max_clock    "${_gs_max}MHz"
    printf '  %-22s = %s\n' auto_floor   "${_gs_aut}MHz"
    printf '  %-22s = %s\n' min_pwrlevel "$_gs_minp"
    printf '  %-22s = %s\n' max_pwrlevel "$_gs_maxp"
    printf '  %-22s = %s\n' cur_freq     "$_gs_cur"
    printf '  %-22s = %s\n' min_freq     "$_gs_fmin"
    printf '  %-22s = %s\n' max_freq     "$_gs_fmax"
    printf '  %-22s = %s\n' governor     "$_gs_gov"
    printf '  %-22s = %s\n' busy_percent "$_gs_busy"
    printf '  %-22s = %s\n' idle_timer   "$_gs_idle"
    printf '  %-22s = %s\n' floor_level  "$_gs_flv"
    printf '  %-22s = %s\n' ceiling      "$_gs_ceil"
    printf '  %-22s = %s\n' daemon       "$_gs_dmn"
}
