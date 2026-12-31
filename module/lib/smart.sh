#!/system/bin/sh
# 子功能：线程亲和性优化（Aether 风格语义绑核 + AkiAppOpt 式低开销）
# 借鉴 NetizenNemo/Aether_OptExt 的语义占位符思路 + AkiHaza/AkiAppOpt 的低开销机制。
#
# 优化点（相比旧版烧 330s CPU 的暴力轮询）：
#  1) 规则从外部 threads.conf 读取，热加载（mtime 变化才重载）
#  2) 前台检测降频 + 只在 app 切换时全量绑核；同 app 低频轻量重扫
#  3) 每线程零 fork：优先级用纯 shell 算术，不用 printf|tr|wc
#  4) 只写线程 affinity（taskset mask），不碰频率/温控/其它节点

BASE=/sys/devices/system/cpu/cpufreq
DATA_ROOT=/data/adb/houji-tweaks
STATE_DIR="$DATA_ROOT/state"
THREADS_CONF="$DATA_ROOT/threads.conf"

# ---------- 拓扑探测（按频率分层，缓存）----------
_aether_topo() {
    [ -n "${_TOPO_READY:-}" ] && return 0
    _max=-1; _min=999999999; _hp_pol=""; _e_pol=""
    for d in "$BASE"/policy*; do
        [ -d "$d" ] || continue
        n=${d##*policy}
        case "$n" in ''|*[!0-9]*) continue ;; esac
        f=$(cat "$d/cpuinfo_max_freq" 2>/dev/null)
        is_num "$f" || continue
        cpus=$(cat "$d/related_cpus" 2>/dev/null | tr ' ' ',')
        [ -n "$cpus" ] || cpus=$n
        if [ "$f" -gt "$_max" ]; then _max=$f; _hp_pol=$cpus; fi
        if [ "$f" -lt "$_min" ]; then _min=$f; _e_pol=$cpus; fi
    done
    _E_CORE=$_e_pol; _HP_CORE=$_hp_pol
    _online=$(cat /sys/devices/system/cpu/online 2>/dev/null)
    _P_CORE=""
    case "$_online" in
        *-*)
            _s=${_online%-*}; _e=${_online#*-}; _i=$_s
            while [ "$_i" -le "$_e" ]; do
                case ",$_E_CORE," in *",$_i,"*) _i=$((_i+1)); continue ;; esac
                case ",$_HP_CORE," in *",$_i,"*) _i=$((_i+1)); continue ;; esac
                if [ -z "$_P_CORE" ]; then _P_CORE=$_i; else _P_CORE="$_P_CORE,$_i"; fi
                _i=$((_i+1))
            done ;;
    esac
    _ALL_CORE=$_online
    [ -n "$_E_CORE" ] || _E_CORE=$_online
    [ -n "$_HP_CORE" ] || _HP_CORE=$_online
    _TOPO_READY=1
    log smart "topo e=$_E_CORE p=$_P_CORE hp=$_HP_CORE"
}

# CPU 列表 -> 十六进制 mask（toybox taskset 只认 mask，不要 0x 前缀）
cpu_to_mask() {
    _cores=$1; _mask=0
    _oldifs=$IFS; IFS=","
    for _c in $_cores; do
        case "$_c" in
            *-*) _s=${_c%-*}; _e=${_c#*-}
                 while [ "$_s" -le "$_e" ]; do _mask=$((_mask | (1 << _s))); _s=$((_s+1)); done ;;
            ''|*[!0-9]*) ;;
            *) _mask=$((_mask | (1 << _c))) ;;
        esac
    done
    IFS=$_oldifs
    printf '%x' "$_mask"
}

_aether_expand() {
    case "$1" in
        '{e_core}'|e) printf '%s' "$_E_CORE" ;;
        '{p_core}'|p) printf '%s' "$_P_CORE" ;;
        '{hp_core}'|hp) printf '%s' "$_HP_CORE" ;;
        '{all_core}') printf '%s' "$_ALL_CORE" ;;
        '{p1_core}'|'{p2_core}') printf '%s' "$_P_CORE" ;;
        *) printf '%s' "$1" ;;
    esac
}

# 优先级（纯 shell 算术，零 fork）：精确=1000+len, []=500+nw, ?=300+nw, *=100+nw
_rule_prio() {
    _pat=$1
    [ -z "$_pat" ] && { _PRIO=200; return; }
    case "$_pat" in
        *'*'*|*'?'*|*'['*)
            # 数非通配字符：逐个剥掉 * ? [ ]
            _s=$_pat; _nw=0
            while [ -n "$_s" ]; do
                _c=${_s%${_s#?}}   # 首字符
                case "$_c" in '*'|'?'|'['|']') ;; *) _nw=$((_nw+1)) ;; esac
                _s=${_s#?}
            done
            case "$_pat" in
                *'['*) _PRIO=$((500 + _nw)) ;;
                *'?'*) _PRIO=$((300 + _nw)) ;;
                *) _PRIO=$((100 + _nw)) ;;
            esac ;;
        *) _PRIO=$((1000 + ${#_pat})) ;;
    esac
}

_glob_match() {
    case "$2" in
        $1) return 0 ;;
        *) return 1 ;;
    esac
}

# ---------- 规则加载：外部 conf（热加载，mtime 变化才重读）----------
# 全局规则：用换行分隔（避免线程名含空格被拆），here-doc 遍历
_THREAD_RULES=""
_CONF_MTIME=0
_load_rules() {
    [ -r "$THREADS_CONF" ] || return 0
    _mt=$(stat -c %Y "$THREADS_CONF" 2>/dev/null || echo 0)
    [ "$_mt" = "$_CONF_MTIME" ] && [ -n "$_THREAD_RULES" ] && return 0
    _CONF_MTIME=$_mt
    _THREAD_RULES=""
    while IFS= read -r _line || [ -n "$_line" ]; do
        case "$_line" in ''|\#*) continue ;; esac
        # 去掉行尾注释：只在 " #" 前剥离（保留线程名里以 # 开头的 glob，如 #pty-wqp-*）
        case "$_line" in
            *' #'*) _line=${_line%% #*} ;;
        esac
        # 支持 : 或 空格分隔：包名:线程:层
        _p1=${_line%%:*}; _rest=${_line#*:}
        [ "$_rest" = "$_line" ] && continue
        _p2=${_rest%%:*}; _p3=${_rest##*:}
        [ -z "$_p1" ] && continue
        # 存成 "包名|线程|层" 用 | 连接（这里只做字符串拼接，不解析，避免 ash 的 %%| 坑）
        _entry="$_p1|$_p2|$_p3"
        if [ -z "$_THREAD_RULES" ]; then _THREAD_RULES=$_entry; else _THREAD_RULES="$_THREAD_RULES
$_entry"; fi
    done < "$THREADS_CONF"
    _rule_count=0
    while IFS= read -r _x; do
        [ -n "$_x" ] && _rule_count=$((_rule_count+1))
    done <<EOF
$_THREAD_RULES
EOF
    log smart "rules loaded: $_rule_count from threads.conf"
}

# 取某包名的规则子集（从外部 conf + 内置兜底）
_aether_rules_for() {
    _pkg=$1; _out=""
    while IFS= read -r _r; do
        [ -z "$_r" ] && continue
        # 解析 | 分隔（用 IFS read，避免 ash %%| 坑）
        IFS='|' read -r _rp _rt _rl <<EOF2
$_r
EOF2
        # 包名精确或通配匹配
        _glob_match "$_rp" "$_pkg" || continue
        if [ -z "$_out" ]; then _out="$_r"; else _out="$_out
$_r"; fi
    done <<EOF
$_THREAD_RULES
EOF
    [ -n "$_out" ] && { printf '%s' "$_out"; return; }
    # 内置兜底（未收录 app）——格式统一为 包名|线程名|层
    case "$_pkg" in
        com.tencent.*|com.miHoYo.*|com.kurogame.*|com.netease.*|com.pubg.*|com.rekoo.*|com.levelinfinite.*)
            printf '*|RenderThread|p *|UnityMain|hp *|GameThread|hp *|Thread-*|p' ;;
        *) printf '*|RenderThread|p' ;;
    esac
}

# ---------- 对单个 app 绑核（每线程零 fork）----------
_aether_bind() {
    _pkg=$1
    _pid=$(pidof "$_pkg" 2>/dev/null | awk '{print $1}')
    [ -n "$_pid" ] || return 1
    [ -d "/proc/$_pid/task" ] || return 1
    _rules=$(_aether_rules_for "$_pkg")
    [ -n "$_rules" ] || return 0
    aether_bind_leave
    _bound=0
    for _td in /proc/$_pid/task/*; do
        _tid=${_td##*/}
        { read -r _comm < "$_td/comm"; } 2>/dev/null || continue
        _best_prio=-1; _best_cpus=""
        while IFS= read -r _r; do
            [ -z "$_r" ] && continue
            IFS='|' read -r _rp _rt _rl <<EOF2
$_r
EOF2
            _glob_match "$_rt" "$_comm" || continue
            _rule_prio "$_rt"
            if [ "$_PRIO" -gt "$_best_prio" ]; then
                _best_prio=$_PRIO
                _best_cpus=$(_aether_expand "$_rl")
            fi
        done <<EOF
$_rules
EOF
        [ -n "$_best_cpus" ] || continue
        # render_guard：渲染线程必须与性能核有交集，且目标 >=2 核
        case "$_comm" in
            RenderThread*|UnityGfx*|RHIThread*|Gfx*|Vulkan*|Surface*)
                case ",$_best_cpus," in
                    *"${_HP_CORE%%,}"*|*"${_P_CORE%%,}"*) ;;
                    *) _best_cpus=$_HP_CORE ;;
                esac ;;
        esac
        # 核数 >=2（纯 shell）
        _nc=0; _oldifs=$IFS; IFS=","
        for _one in $_best_cpus; do
            case "$_one" in
                *-*) _s=${_one%-*}; _e=${_one#*-}; _nc=$((_nc + _e - _s + 1)) ;;
                ''|*[!0-9]*) ;;
                *) _nc=$((_nc + 1)) ;;
            esac
        done
        IFS=$_oldifs
        [ "$_nc" -lt 2 ] && continue
        taskset -p "$(cpu_to_mask "$_best_cpus")" "$_tid" >/dev/null 2>&1 && {
            _bound=$((_bound+1)); echo "$_tid" >> "$STATE_DIR/aether_bound_tids"
        }
    done
    [ "$_bound" -gt 0 ] && log smart "bind $_pkg: $_bound threads"
    return 0
}

aether_bind_leave() {
    [ -f "$STATE_DIR/aether_bound_tids" ] || return 0
    while read -r _tid; do
        [ -n "$_tid" ] && taskset -p "$(cpu_to_mask "$_ALL_CORE")" "$_tid" >/dev/null 2>&1
    done < "$STATE_DIR/aether_bound_tids"
    rm -f "$STATE_DIR/aether_bound_tids" 2>/dev/null
}

aether_restore() {
    aether_bind_leave
    log smart "restore 完成（线程 affinity 已还原）"
}

# ---------- 守护（低开销：前台降频 + 切换驱动 + 轻量重扫）----------
_aether_idle_sleep() {
    if screen_is_on; then sleep "$_scan"; else sleep 30; fi
}

aether_daemon_init() {
    _aether_topo
    _load_rules
    _SM_SCAN=$(cfg SMART_SCAN_SEC 3); is_num "$_SM_SCAN" || _SM_SCAN=3; [ "$_SM_SCAN" -lt 2 ] && _SM_SCAN=2
    _SM_RESCAN=$(cfg SMART_RESCAN_ROUNDS 8); is_num "$_SM_RESCAN" || _SM_RESCAN=8
    log smart "daemon start (low-overhead) scan=${_SM_SCAN}s rescan=${_SM_RESCAN}r"
    _SM_PKG=""; _SM_ROUND=0
    return 0
}

aether_tick() {
    if [ "$(cfg ENABLE_SMART 0)" = 1 ] && [ "$(cfg SMART_BIND_THREADS 0)" = 1 ]; then
        _load_rules   # conf 变化才重载
        _pkg=$(freq_foreground_pkg)
        if [ -n "$_pkg" ]; then
            if [ "$_pkg" != "$_SM_PKG" ]; then
                # app 切换：全量绑核一次
                aether_bind_leave
                _aether_bind "$_pkg"
                _SM_PKG=$_pkg; _SM_ROUND=0
            else
                # 同 app：每 N 轮才轻量重扫一次（抓新线程/改名）
                _SM_ROUND=$((_SM_ROUND + 1))
                if [ "$_SM_ROUND" -ge "$_SM_RESCAN" ]; then
                    _SM_ROUND=0
                    _aether_bind "$_pkg"
                fi
            fi
        fi
        if screen_is_on; then _SM_NEXT=$(( $(_poll_now) + _SM_SCAN )); else _SM_NEXT=$(( $(_poll_now) + 30 )); fi
    else
        _SM_NEXT=$(( $(_poll_now) + 5 ))
    fi
}

aether_status() {
    echo "=== 线程优化（Aether 风格 · 低开销）==="
    echo "总开关     : $(cfg ENABLE_SMART 0)"
    echo "线程绑核   : $(cfg SMART_BIND_THREADS 0)"
    echo "前台扫描   : $(cfg SMART_SCAN_SEC 3)s"
    echo "同app重扫  : 每 $(cfg SMART_RESCAN_ROUNDS 8) 轮"
    echo "规则文件   : $THREADS_CONF ($([ -r "$THREADS_CONF" ] && echo 存在 || echo 缺失))"
    echo ""
    _TOPO_READY=""; _aether_topo
    echo "拓扑展开   : e=$_E_CORE p=$_P_CORE hp=$_HP_CORE"
    echo -n "当前前台   : "; freq_foreground_pkg
    echo "绑定记录   : $(wc -l < "$STATE_DIR/aether_bound_tids" 2>/dev/null || echo 0) 线程"
}
