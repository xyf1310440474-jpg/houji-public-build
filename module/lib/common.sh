#!/system/bin/sh
# 公共库：路径、日志、配置、节点读写、子功能包装、守护进程
# 被 post-fs-data.sh / service.sh / bin/tweaks 共同 source

MODDIR=${MODDIR:-${0%/*}}
[ -f "$MODDIR/module.prop" ] || MODDIR=${0%/*}

DATA_DIR=${HOUJI_DATA_DIR:-/data/adb/houji-tweaks}
CONF="$DATA_DIR/config.conf"
LOG_DIR="$DATA_DIR/logs"
STATE="$DATA_DIR/state"
mkdir -p "$DATA_DIR" "$LOG_DIR" "$STATE" 2>/dev/null

MODULE_ID=houji_tweaks
MODULE_VER=$(sed -n 's/^version=//p' "$MODDIR/module.prop" 2>/dev/null)

# /proc 根路径可注入，离线测试才能伪造 cgroup / cmdline
PROC_ROOT=${HOUJI_PROC:-/proc}
# sysfs / sysctl 根路径同样可注入，性能调优那套规则才能离线验证
SYS_ROOT=${HOUJI_SYS:-/sys}
PROC_SYS=${HOUJI_PSYS:-/proc/sys}

# ---------- 日志 ----------
# 每个功能一个日志文件，主日志只记开始/结果，便于一眼看出谁挂了
log() {  # log <feature> <msg...>
    _f=$1; shift
    printf '%s [%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "$_f" "$*" >> "$LOG_DIR/$_f.log" 2>/dev/null
}
logmain() {
    printf '%s %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" >> "$LOG_DIR/main.log" 2>/dev/null
}
trim_log() {
    for _f in main susfs bore gpu thermal info; do
        [ -f "$LOG_DIR/$_f.log" ] || continue
        tail -n 200 "$LOG_DIR/$_f.log" > "$LOG_DIR/$_f.log.t" 2>/dev/null &&
            mv -f "$LOG_DIR/$_f.log.t" "$LOG_DIR/$_f.log" 2>/dev/null
    done
}

# ---------- 配置 ----------
load_conf() {
    [ -f "$CONF" ] || cp -f "$MODDIR/default.conf" "$CONF" 2>/dev/null
    [ -f "$CONF" ] && . "$CONF"
}
# cfg <KEY> <默认值>
# 原来每次都 sed | tail 读配置文件 —— 两个进程，su 通道下 20~40ms。
# thermal_status / gpu_status / cmd_json 里一共几十处 cfg()，光这一项就上秒。
# 现在先查 conf_bulk 已经解析好的 C_<KEY>（纯变量），未命中才回退到文件读取
# （conf_set 之后需要重新 conf_bulk 才能看到新值，调用方已经在这么做）。
_CFG_CACHE_OK=0
cfg() {
    if [ "$_CFG_CACHE_OK" = 1 ]; then
        eval "_cv=\${C_$1:-}"
        if [ -n "$_cv" ]; then printf '%s' "$_cv"; return 0; fi
        printf '%s' "$2"; return 0
    fi
    _v=$(sed -n "s/^$1=//p" "$CONF" 2>/dev/null | tail -n 1)
    case "$_v" in
        \"*\") _v=${_v#\"}; _v=${_v%\"} ;;
        \'*\') _v=${_v#\'}; _v=${_v%\'} ;;
    esac
    if [ -n "$_v" ]; then printf '%s' "$_v"; else printf '%s' "$2"; fi
}
# 写配置必须可靠：这里原来用 `sed -i`，而 Android 各版本 toybox/busybox 的
# sed 对 -i 支持不一致，失败又被 2>/dev/null 吞掉 —— 表现就是「开关点了、
# 提示成功了、刷新一下又弹回去」。改成纯 shell 重写到临时文件再原子 mv。
conf_set() {  # conf_set <KEY> <VALUE>
    [ -f "$CONF" ] || cp -f "$MODDIR/default.conf" "$CONF" 2>/dev/null
    _k=$1
    # 值里不需要双引号；留着会破坏 . source 的引号配对
    _v=$(printf '%s' "$2" | tr -d '"')
    _tmp="$CONF.tmp.$$"
    _done=0
    : > "$_tmp" 2>/dev/null || return 1
    if [ -f "$CONF" ]; then
        while IFS= read -r _line || [ -n "$_line" ]; do
            case "$_line" in
                "$_k="*)
                    if [ "$_done" = 0 ]; then
                        printf '%s="%s"\n' "$_k" "$_v" >> "$_tmp"
                        _done=1
                    fi ;;
                *) printf '%s\n' "$_line" >> "$_tmp" ;;
            esac
        done < "$CONF"
    fi
    [ "$_done" = 1 ] || printf '%s="%s"\n' "$_k" "$_v" >> "$_tmp"
    # mv 在同一目录内是原子 rename：写一半掉电也不会留下半截配置
    if mv -f "$_tmp" "$CONF" 2>/dev/null; then
        chmod 644 "$CONF" 2>/dev/null
        return 0
    fi
    rm -f "$_tmp" 2>/dev/null
    logmain "conf_set $_k FAILED (tmp=$_tmp)"
    return 1
}

# 一次性把整份配置读进 C_<KEY> 变量。
# cfg() 每次调用都是一个 sed 子进程，JSON 接口原来要调二十多次 ——
# 在手机上就是二十多次 fork，WebUI 每轮轮询都吃这个开销。
# 迁移清理旧版 memcomp 键（Pulse 底座不再使用）
conf_migrate() {
    [ -f "$CONF" ] || return 0
    grep -qE '^(MEMCOMP_SDDC|MEMCOMP_COMPRESSOR)=' "$CONF" || return 0
    _mtmp="$CONF.migrate.$$"
    grep -vE '^(MEMCOMP_SDDC|MEMCOMP_COMPRESSOR)=' "$CONF" > "$_mtmp" 2>/dev/null || return 0
    mv -f "$_mtmp" "$CONF" 2>/dev/null || { rm -f "$_mtmp"; return 1; }
    logmain "config 迁移：移除旧键 MEMCOMP_SDDC / MEMCOMP_COMPRESSOR"
    return 0
}

conf_bulk() {
    [ -f "$CONF" ] || cp -f "$MODDIR/default.conf" "$CONF" 2>/dev/null
    [ -f "$CONF" ] || return 1
    while IFS= read -r _bl || [ -n "$_bl" ]; do
        case "$_bl" in ''|\#*) continue ;; esac
        case "$_bl" in *=*) ;; *) continue ;; esac
        _bk=${_bl%%=*}
        _bv=${_bl#*=}
        # 变量名白名单，杜绝把奇怪的行 eval 进来
        case "$_bk" in ''|*[!A-Za-z0-9_]*) continue ;; esac
        case "$_bv" in
            \"*\") _bv=${_bv#\"}; _bv=${_bv%\"} ;;
            \'*\') _bv=${_bv#\'}; _bv=${_bv%\'} ;;
        esac
        eval "C_$_bk=\$_bv"
    done < "$CONF"
    _CFG_CACHE_OK=1
    return 0
}

# cv <KEY> <默认>：优先用 conf_bulk 的缓存，没有就回退单读
cv() {
    eval "_cvx=\${C_$1-}"
    if [ -n "$_cvx" ]; then printf '%s' "$_cvx"; else printf '%s' "$2"; fi
}

# ---------- 节点读写 ----------
# 读节点结果直接放全局变量 _NG，不要 printf 输出。
# 原因：su 通道下 fork 一次外部命令要 18~27ms，而 $(node_get ...) 这种写法
# 即使函数内部全是内建命令，命令替换本身也会 fork 一个子 shell。
# 实测 node_get x10 = 270ms，纯内建 read x10 = 15ms —— 差 18 倍，
# 全部来自 $(...) 的子 shell。改成写全局变量后调用方直接用 $_NG，零 fork。
_NG=""
node_get() {
    # 走 _readf 而不是自己 read：/proc/sys 下的整数节点必须一次读完
    # （内建 read 只能拿到首字节，sched_burst_penalty_scale 768 会读成 7）。
    _NG=""
    _readf "$1" || return 1
    _NG=$_RF
    return 0
}
node_set() {  # 不写换行，sysfs 多数不接受
    [ -e "$1" ] || return 1
    printf '%s' "$2" > "$1" 2>/dev/null
}
is_num() { case "$1" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }

# 安全读一行，结果放 _RF。
# 直接 `read -r x < 不存在的文件` 会把 "No such file or directory" 喷到 stderr，
# 而 stderr 会被 exec 回传给 WebUI 的诊断面板 —— 全是噪音，真出问题反而看不清。
#
# 绝对不能用 shell 内建 read 读 procfs 的 sysctl 节点！
# 实测（本机 busybox ash，Android 17）：`read` 是逐字节调 read(2) 的，
# 而内核 proc_dointvec 在 *ppos > 0 时直接返回 0（EOF），
# 于是 /proc/sys/vm/swappiness 真实值 130 只能读到 "1"，
# watermark_scale_factor 真实值 200 只能读到 "2"，
# net/core/rmem_max 真实值 8388608 只能读到 "8"。
# 这会让「原值备份 / 状态显示 / 比较判断」全部基于错值，
# 而且症状极隐蔽 —— 数字看着正常，只是少了几位。
# 因此统一用 cat（一次 read 系统调用读完，走同样的 ppos 语义但只读一次）。
_readf() {
    _RF=""
    [ -r "$1" ] || return 1
    case "$1" in
        /proc/sys/*)
            # 内核 proc_dointvec / proc_douintvec 在 *ppos > 0 时直接 EOF，
            # 内建 read 是逐字节读的，只能拿到第一个字符
            # （swappiness 130 -> "1"，rmem_max 8388608 -> "8"，
            #   sched_burst_penalty_scale 768 -> "7"）。
            # /proc/sys 下几乎所有节点都是这类处理器，只能一次系统调用读完，
            # 也就是必须 fork 一个 tr —— 这里不能省。
            _RF=$(tr -d '\n' < "$1" 2>/dev/null) || { _RF=""; return 1; } ;;
        *)
            # sysfs 单值属性 / procfs 的 seq_file（cmdline、mm_stat 等）
            # read 一次读全，用内建免掉 fork。
            IFS= read -r _RF < "$1" 2>/dev/null || { _RF=""; return 1; } ;;
    esac
    return 0
}
have() { command -v "$1" >/dev/null 2>&1; }

# ---------- 设备识别 ----------
# 小米 ROM 的 ro.product.model 在部分版本里是型号代码（2407FRK8EC）而不是市场名，
# 直接显示用户根本认不出自己手机。按 marketname -> model -> device 依次退。
# 纯内建去空白：原来 pipe 到 tr 再 sed 是 2 个进程，
# device_market 一次要跑 5 遍 = 10 个进程，su 通道下 100ms 起。
# 结果写全局 _DC（同 node_get 的理由）
_DC=""
_dev_clean() {
    _dc=$1
    # 去掉首尾空白（含 \r），纯 shell 实现
    while :; do
        case "$_dc" in
            ' '*|'	'*) _dc=${_dc#?} ;;
            *) break ;;
        esac
    done
    while :; do
        case "$_dc" in
            *' '|*'	'|*'
') _dc=${_dc%?} ;;
            *) break ;;
        esac
    done
    _DC=$_dc
}

# 逐 key 查 getprop 并缓存结果。
# 不要改成「一次 getprop 拿全量再筛」：全量输出 3184 行、要 76ms，
# 而单查一个 key 只要 10ms —— 我们需要的那几个 key 加起来比全量便宜得多。
# 更不要对全量字符串做 case 模式匹配：ash 上是 O(n*m) 回溯，
# 实测能把 json 从 1s 拖到 42s。
# 结果写全局 _PV（同 node_get 的理由：$(...) 会 fork 子 shell，
# 子 shell 里设的缓存变量回到父进程就没了，等于每轮都重新 getprop）。
_PV=""
_prop() {  # _prop <key> -> 结果在 _PV
    case "$1" in
        ro.product.marketname)         [ -n "${_P_MKT+x}" ]  && { _PV=$_P_MKT;  return 0; } ;;
        ro.product.vendor.marketname)  [ -n "${_P_VMKT+x}" ] && { _PV=$_P_VMKT; return 0; } ;;
        ro.product.odm.marketname)     [ -n "${_P_OMKT+x}" ] && { _PV=$_P_OMKT; return 0; } ;;
        ro.product.product.marketname) [ -n "${_P_PMKT+x}" ] && { _PV=$_P_PMKT; return 0; } ;;
        ro.product.system.marketname)  [ -n "${_P_SMKT+x}" ] && { _PV=$_P_SMKT; return 0; } ;;
        ro.product.model)              [ -n "${_P_MODEL+x}" ] && { _PV=$_P_MODEL; return 0; } ;;
        ro.product.device)             [ -n "${_P_DEV+x}" ] && { _PV=$_P_DEV;   return 0; } ;;
        ro.product.vendor.device)      [ -n "${_P_VDEV+x}" ] && { _PV=$_P_VDEV; return 0; } ;;
        ro.build.version.release)      [ -n "${_P_REL+x}" ] && { _PV=$_P_REL;   return 0; } ;;
        ro.board.platform)             [ -n "${_P_PLAT+x}" ] && { _PV=$_P_PLAT; return 0; } ;;
    esac
    _pv=$(getprop "$1" 2>/dev/null) || return 1
    # 去首尾空白（纯内建，不 fork）
    while :; do case "$_pv" in ' '*) _pv=${_pv#?} ;; *) break ;; esac; done
    while :; do case "$_pv" in *' ') _pv=${_pv%?} ;; *) break ;; esac; done
    case "$1" in
        ro.product.marketname)         _P_MKT=$_pv ;;
        ro.product.vendor.marketname)  _P_VMKT=$_pv ;;
        ro.product.odm.marketname)     _P_OMKT=$_pv ;;
        ro.product.product.marketname) _P_PMKT=$_pv ;;
        ro.product.system.marketname)  _P_SMKT=$_pv ;;
        ro.product.model)              _P_MODEL=$_pv ;;
        ro.product.device)             _P_DEV=$_pv ;;
        ro.product.vendor.device)      _P_VDEV=$_pv ;;
        ro.build.version.release)      _P_REL=$_pv ;;
        ro.board.platform)             _P_PLAT=$_pv ;;
    esac
    _PV=$_pv
    return 0
}

device_market() {
    for _p in ro.product.marketname ro.product.vendor.marketname \
              ro.product.odm.marketname ro.product.product.marketname \
              ro.product.system.marketname; do
        _prop "$_p"; _dev_clean "$_PV"; _v=$_DC
        [ -n "$_v" ] && { printf '%s' "$_v"; return 0; }
    done
    return 1
}

device_code() {  # 代号：houji
    _prop ro.product.device; _dev_clean "$_PV"; _v=$_DC
    [ -n "$_v" ] || { _prop ro.product.vendor.device; _dev_clean "$_PV"; _v=$_DC; }
    printf '%s' "$_v"
}

# 型号代码特征：以数字开头、长度 >= 8、不含空格（如 2407FRK8EC）
_dev_is_sku() {
    case "$1" in
        [0-9]*) case "$1" in *' '*) return 1 ;; esac
                [ ${#1} -ge 8 ] && return 0 ;;
    esac
    return 1
}

device_name() {  # 给人看 / 给 UI 显示
    _m=$(device_market) && [ -n "$_m" ] && { printf '%s' "$_m"; return 0; }
    _prop ro.product.model; _dev_clean "$_PV"; _m=$_DC
    [ -n "$_m" ] && ! _dev_is_sku "$_m" && { printf '%s' "$_m"; return 0; }
    _d=$(device_code)
    [ -n "$_d" ] && { printf '%s' "$_d"; return 0; }
    printf '未知设备'
}

device_label() {  # "Xiaomi 14 · houji"，代号与市场名相同时不重复
    _n=$(device_name); _c=$(device_code)
    if [ -n "$_c" ] && [ "$_c" != "$_n" ]; then
        printf '%s · %s' "$_n" "$_c"
    else
        printf '%s' "$_n"
    fi
}

# ---------- 子功能包装 ----------
# 关键设计：任何子功能失败都只记一条 FAIL，绝不中断后面的功能，
# 也绝不让 post-fs-data 卡死（那会导致开不了机）。
run_feature() {  # run_feature <name> <func> [args...]
    _n=$1; shift
    _t0=$(date +%s)
    logmain "begin $_n"
    ( "$@" ) >> "$LOG_DIR/$_n.log" 2>&1
    _rc=$?
    _cost=$(( $(date +%s) - _t0 ))
    if [ "$_rc" -eq 0 ]; then
        logmain "ok    $_n (${_cost}s)"
    else
        logmain "FAIL  $_n rc=$_rc (${_cost}s)"
    fi
    return 0
}

# ---------- 守护进程 ----------
# pid 由守护进程自己写（见 bin/tweaks 的 __daemon 入口）。
# 原来用 `setsid ... &` 再记 $!，但 setsid 在部分场景会 fork 一次后自身退出，
# $! 指向的是已经死掉的父进程，daemon_alive 永远为假 —— UI 就会一直显示
# 「守护已停止」，用户以为开了没生效。
daemon_start() {  # daemon_start <tag> <cmd...>
    _tag=$1; shift
    daemon_stop "$_tag"
    rm -f "$STATE/$_tag.pid" 2>/dev/null
    # setsid 让守护脱离调用者的进程组，UI 退出后不会被一起带走；
    # 极少数环境没有 setsid（比如 PC 上跑离线测试），退化成普通后台启动。
    if have setsid; then
        HOUJI_PIDFILE="$STATE/$_tag.pid" setsid "$@" </dev/null >>"$LOG_DIR/$_tag.log" 2>&1 &
    else
        HOUJI_PIDFILE="$STATE/$_tag.pid" "$@" </dev/null >>"$LOG_DIR/$_tag.log" 2>&1 &
    fi
    _i=0
    while [ "$_i" -lt 20 ]; do
        [ -s "$STATE/$_tag.pid" ] && break
        _i=$((_i + 1))
        sleep 0.1 2>/dev/null || sleep 1
    done
    if daemon_alive "$_tag"; then
        logmain "daemon $_tag -> pid $(cat "$STATE/$_tag.pid" 2>/dev/null)"
        return 0
    fi
    logmain "daemon $_tag FAILED to start（见 $LOG_DIR/$_tag.log）"
    return 1
}

daemon_stop() {
    _tag=${1:-}
    _pf="$STATE/$_tag.pid"
    if [ -f "$_pf" ]; then
        _pid=$(cat "$_pf" 2>/dev/null)
        [ -n "$_pid" ] && kill "$_pid" 2>/dev/null
        rm -f "$_pf"
    fi
    # 兜底按 cmdline 清理：模块升级、开机重启后常残留老进程继续抢节点，
    # 两套守护同时写 kgsl 会互相覆盖，看起来就是「越调越卡」。
    [ -n "$_tag" ] && daemon_kill_all "$_tag"
}

daemon_kill_all() {  # 杀掉所有 __daemon <tag> 残留进程
    # 原来对每个 /proc/<pid>/cmdline 都 fork 一次 tr + 一次 grep，
    # 游戏场景 1000+ 进程 => 2000+ fork => feature 开关卡 10 秒。
    # 改用 shell 内建 read：cmdline 是 seq_file，read 能一次读完整串，
    # NUL 被读成空，cmdline 会连成 "…tweaks__daemon<tag>"，
    # 因此两种分隔形式都匹配，兼容性不变。全程零 fork。
    for _d in "$PROC_ROOT"/[0-9]*; do
        _p=${_d##*/}
        [ "$_p" = "$$" ] && continue
        [ -r "$_d/cmdline" ] || continue
        IFS= read -r _c < "$_d/cmdline" 2>/dev/null || true
        case "$_c" in
            *"__daemon $1"*|*"__daemon$1"*) kill "$_p" 2>/dev/null ;;
        esac
    done
}

daemon_alive() {
    _pf="$STATE/$1.pid"
    [ -f "$_pf" ] || return 1
    # 内建 read 取代 $(cat)：WebUI 每轮轮询要查两个守护，
    # 每次 $(cat) 都是一次 fork，su 通道下 20~40ms
    _pid=""
    IFS= read -r _pid < "$_pf" 2>/dev/null
    is_num "$_pid" || return 1
    kill -0 "$_pid" 2>/dev/null || return 1
    # PID 复用校验：确认真是我们的守护，而不是同号的别的进程
    if [ -r "$PROC_ROOT/$_pid/cmdline" ]; then
        # 内建 read 替代 tr|grep，避免每次存活检查都 fork 两个进程
        IFS= read -r _cl < "$PROC_ROOT/$_pid/cmdline" 2>/dev/null || true
        case "$_cl" in *"__daemon $1"*|*"__daemon$1"*) ;; *) return 1 ;; esac
    fi
    return 0
}

# ---------- 冲突检测 ----------
# 别的模块也在接管 GPU/kgsl 时，本模块的 GPU 部分主动让位，
# 避免两边每 0.3s 互相覆盖、越调越卡。
gpu_conflict() {
    for _d in /data/adb/modules/*; do
        [ -d "$_d" ] || continue
        case "${_d##*/}" in
            houji_tweaks|houji-tweaks) continue ;;
        esac
        if grep -qiE 'gpu|kgsl|adreno|boost' "$_d/module.prop" 2>/dev/null; then
            printf '%s' "${_d##*/}"
            return 0
        fi
    done
    return 1
}

# ---------- r4：亮屏判断 / 前台包共享缓存（替代各守护各自 dumpsys） ----------
# 亮屏：读 DRM DPMS（内建 read，零 fork）；节点不存在时按亮屏处理（保持旧行为）
screen_is_on() {
    _so_d=""
    { read -r _so_d < /sys/class/drm/card0-DSI-1/dpms; } 2>/dev/null
    [ -n "$_so_d" ] || return 0
    [ "$_so_d" = "On" ]
}

# 当前前台包：缓存到 $STATE/fg，TTL 秒内直接读缓存；灭屏时 TTL 放宽到 30s
# 输出包名（可能为空）
fg_pkg_get() {
    # 若有 logcat 事件守护在跑，state/fg 由事件实时维护，直接信它（零轮询）
    if daemon_alive fg; then
        _fg_pkg=""; _fg_ts=""
        if [ -r "$STATE/fg" ]; then
            { read -r _fg_pkg _fg_ts < "$STATE/fg"; } 2>/dev/null
        fi
        if [ -n "$_fg_pkg" ]; then printf '%s' "$_fg_pkg"; return 0; fi
    fi
    _fg_ttl=${1:-3}
    if ! screen_is_on; then _fg_ttl=30; fi
    _fg_now=$(date +%s 2>/dev/null)
    _fg_pkg=""; _fg_ts=""
    if [ -r "$STATE/fg" ]; then
        { read -r _fg_pkg _fg_ts < "$STATE/fg"; } 2>/dev/null
    fi
    if [ -n "$_fg_pkg" ] && [ -n "$_fg_ts" ] && [ $((_fg_now - _fg_ts)) -ge 0 ] && [ $((_fg_now - _fg_ts)) -lt "$_fg_ttl" ]; then
        printf '%s' "$_fg_pkg"; return 0
    fi
    _fg_top=$(dumpsys activity activities 2>/dev/null | grep -m1 -oE 'mResumedActivity:.*' | grep -oE '[a-zA-Z0-9_.]+/[a-zA-Z0-9_.]+' | head -1)
    [ -z "$_fg_top" ] && _fg_top=$(dumpsys window 2>/dev/null | grep -m1 mCurrentFocus | grep -oE '[a-zA-Z0-9_.]+/[a-zA-Z0-9_.]+' | head -1)
    _fg_pkg=${_fg_top%%/*}
    printf '%s %s\n' "$_fg_pkg" "$_fg_now" > "$STATE/fg" 2>/dev/null
    printf '%s' "$_fg_pkg"
}

# 前台事件守护（r4.1）：常驻读 events 缓冲的 wm_set_resumed_activity 事件，
# 切 app 时立刻把包名写进 $STATE/fg，供 fg_pkg_get 直接读取（不再轮询 dumpsys）
fg_events_daemon() {
    while :; do
        logcat -b events -s wm_set_resumed_activity 2>/dev/null | while IFS= read -r _ln; do
            # 只认 resumeTopActivity 终态：realStartActivityLocked / SplashActivity /
            # bringingFoundTaskToFront 等瞬态会覆盖包名，导致 freq 反复进出游戏档。
            case "$_ln" in
                *'wm_set_resumed_activity: [0,'*'resumeTopActivity'*)
                    _r=${_ln#*wm_set_resumed_activity: }
                    _r=${_r#*0,}
                    _p=${_r%%/*}
                    case "$_p" in ''|*[!A-Za-z0-9_.]*) continue ;; esac
                    printf '%s %s\n' "$_p" "$(date +%s)" > "$STATE/fg"
                    ;;
            esac
        done
        sleep 2
    done
}

