#!/system/bin/sh
# 子功能：温控守门
#
# 不碰 dtsi 里的 trip point，也不碰小米 thermal-engine（那是电池安全的底线）。
# 只写一个 ceiling 文件，让 gpu.sh 自己 clamp —— 两个守护进程不同时抢 kgsl 节点，
# 避免出现「GPU 守护拉高 -> 温控拉低 -> 每秒互殴」的抖动。

THERMAL_ROOT=${HOUJI_THERMAL:-/sys/class/thermal}

# zone 列表开机后不会变，探测一次存下来。
# 原来每轮（5s）都要把所有 thermal_zone 的 type 读一遍，几十个 zone 就是
# 几十次 cat，纯浪费 —— 而且这段逻辑跑在守护进程里，一直占着 CPU。
_TZ=""
thermal_gpu_zones() {
    _TZ=""
    _cf="$STATE/.tz_gpu"
    if [ -s "$_cf" ]; then
        # 缓存带上 THERMAL_ROOT：离线测试/换机型时换了 thermal 根目录，
        # 不能拿上一次的 zone 列表硬套
        _root=""; _zs_c=""
        { IFS='|' read -r _root _zs_c; } < "$_cf" 2>/dev/null
        if [ -n "$_root" ] && [ "$_root" = "$THERMAL_ROOT" ] && [ -n "$_zs_c" ]; then
            _TZ=$_zs_c
            return 0
        fi
    fi
    _out=""
    for _z in $THERMAL_ROOT/thermal_zone*; do
        [ -r "$_z/type" ] || continue
        _n=$(tr -d '\n' < "$_z/type" 2>/dev/null)
        case "$_n" in
            *gpu*|*GPU*|*kgsl*|*adreno*|*gpuss*|*GPUSS*) _out="$_out $_z" ;;
        esac
    done
    if [ -z "$_out" ]; then
        # 没有独立 GPU zone 时退化为「所有非充电/电池 zone 的最高温」
        for _z in $THERMAL_ROOT/thermal_zone*; do
            [ -r "$_z/type" ] || continue
            _n=$(tr -d '\n' < "$_z/type" 2>/dev/null)
            case "$_n" in
                *battery*|*charger*|*usb*|*pa_therm*|*ibat*) continue ;;
            esac
            _out="$_out $_z"
        done
    fi
    _out=${_out# }
    [ -n "$_out" ] || return 1
    printf '%s|%s\n' "$THERMAL_ROOT" "$_out" > "$_cf" 2>/dev/null
    _TZ=$_out
    return 0
}

# 结果写全局 _TMAX（理由同 node_get：$(...) 会 fork 子 shell，
# 而 fast 状态每次轮询都要取温度，fork 一次就是 20~40ms）
_TMAX=0
thermal_temp_max() {
    _m=0
    thermal_gpu_zones; _zs=$_TZ
    [ -n "$_zs" ] || { _TMAX=0; return 1; }
    for _z in $_zs; do
        _v=""
        _readf "$_z/temp"; _v=$_RF
        is_num "$_v" || continue
        # 先挡掉明显非法的超大原始读数（>200000 = 200°C 毫度）。某内核/状态
        # 下个别 thermal_zone 会吐出垃圾值（曾致 WebUI 显示 7704578°C），
        # 在做除法前丢弃，避免 32 位算术对越界值溢出/解析出垃圾。
        [ "$_v" -gt 200000 ] && continue
        [ "$_v" -gt 1000 ] && _v=$((_v / 1000))   # 毫摄氏度
        # 明显异常的读数（0、负数、200 以上）直接丢掉，
        # 一次误读就会把 GPU 压到最低档，那才是真的卡。
        [ "$_v" -le 0 ] && continue
        [ "$_v" -gt 200 ] && continue
        [ "$_v" -gt "$_m" ] && _m=$_v
    done
    _TMAX=$_m
    return 0
}

thermal_apply() {  # <当前温度>
    _t=$1
    _lv=""
    _readf "$STATE/gpu_floor_lv"; _lv=$_RF
    is_num "$_lv" || { log thermal "${_t}C 但没有 GPU 地板在生效，无需干预"; return 0; }
    _max=$(gpu_max_level); is_num "$_max" || _max=$((_lv + 2))
    _new=$((_lv + 2)); [ "$_new" -gt "$_max" ] && _new=$_max

    # 只在真的变化时写盘 + 记日志。
    # 原来每 5 秒无条件写一次，日志一天几万行，既费 flash 又没法排查问题。
    _cur=""
    _readf "$STATE/thermal_ceiling"; _cur=$_RF
    [ "$_cur" = "$_new" ] && return 0

    echo "$_new" > "$STATE/thermal_ceiling" 2>/dev/null
    log thermal "${_t}C 超限 -> ceiling level $_new (原 floor $_lv)"
}

thermal_release() {
    [ -f "$STATE/thermal_ceiling" ] || return 0
    rm -f "$STATE/thermal_ceiling" 2>/dev/null
    log thermal "降温，解除 ceiling"
    if [ -f "$STATE/gpu_floor_lv" ]; then
        # 配置为 0 时由 gpu_set_floor_mhz 自己按本机频率表算
        gpu_set_floor_mhz "$(cfg GPU_GAME_FLOOR_MHZ 0)"
    fi
}

thermal_daemon() {
    _limit=$(cfg THERMAL_LIMIT_C 78); is_num "$_limit" || _limit=78
    _rel=$(cfg THERMAL_RELEASE_SEC 20); is_num "$_rel" || _rel=20
    _poll=$(cfg THERMAL_POLL_SEC 5);   is_num "$_poll" || _poll=5
    # 启动时清掉「没有对应地板」的残留 ceiling。
    # 场景：上次在 68C 阈值下触发了 ceiling=2，之后把阈值改成 90C，
    # 温度再也没到过 90C，_hot 永远是 0，thermal_release 永远不执行 ——
    # 那个 ceiling 就永久留在 state 里，把之后任何 GPU 地板 clamp 到 level 2，
    # 用户设了更高的地板却完全没效果，而且日志里一条都不提。
    if [ -f "$STATE/thermal_ceiling" ] && [ ! -f "$STATE/gpu_floor_lv" ]; then
        rm -f "$STATE/thermal_ceiling" 2>/dev/null
        log thermal "清理残留 ceiling（当前无 GPU 地板在生效）"
    fi
    _hot=0; _cool=0
    log thermal "daemon start limit=${_limit}C release=${_rel}s poll=${_poll}s"
    while :; do
        thermal_temp_max 2>/dev/null; _t=$_TMAX
        if is_num "$_t" && [ "$_t" -gt 0 ]; then
            if [ "$_t" -ge "$_limit" ]; then
                thermal_apply "$_t"
                _hot=1; _cool=0
            else
                # 不只看本进程内的 _hot：重启守护、改阈值都会让 _hot 归零，
                # 但 state 里的 ceiling 还在。只要文件存在且温度低于阈值，
                # 就开始倒计时解除，避免 ceiling 永久卡住。
                [ -f "$STATE/thermal_ceiling" ] && _hot=1
                if [ "$_hot" = 1 ]; then
                    _cool=$((_cool + _poll))
                    if [ "$_cool" -ge "$_rel" ]; then
                        thermal_release
                        _hot=0; _cool=0
                    fi
                fi
            fi
        fi
        if screen_is_on; then sleep "$_poll"; else sleep 15; fi
    done
}

thermal_status() {
    echo "温控:"
    # 三处 $(...) = 三个子 shell，su 通道下各 20~40ms
    thermal_temp_max 2>/dev/null; _ts_t=$_TMAX
    _ts_l=$(cfg THERMAL_LIMIT_C 78)
    gpu_ceiling; _ts_c=$_GC
    printf '  %-20s = %s\n' 当前GPU温度 "${_ts_t}C"
    printf '  %-20s = %s\n' 限制阈值 "${_ts_l}C"
    printf '  %-20s = %s\n' ceiling "$_ts_c"
}
