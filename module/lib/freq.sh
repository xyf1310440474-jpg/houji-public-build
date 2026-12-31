#!/system/bin/sh
# 子功能：CPU 内联调频（不依赖 Scene / FAS，直写 cpufreq policy 上限）
# 机器：houji / SM8650 / 8Gen3，核布局 0-1=A520小 2-4=A720大 5-6=A720中 7=X4超大
# 四组 policy：0=(0-1) 2=(2-4) 5=(5-6) 7=(7)
#
# 设计：
#  - 直接写 scaling_max_freq（实机验证：写低能生效并保持，写高被温度墙挡回）
#  - 游戏前台检测 -> 应用当前档位四组上限；退出还原原厂
#  - 不碰 Scene 的 fas.conf（FAS 是 scene-daemon 用户态逻辑，本功能不依赖它）
#  - 原值开机备份到 state/freq_*.orig，卸载/restore 逐条写回

BASE=/sys/devices/system/cpu/cpufreq

# ---------- 档位表：取最近一档（就近，防写无效值）----------
freq_nearest() {
    _p=$1; _want=$2
    _f="$BASE/policy$_p/scaling_available_frequencies"
    [ -r "$_f" ] || { printf '%s' "$_want"; return; }
    _best=; _db=999999999
    for _x in $(cat "$_f"); do
        case "$_x" in ''|*[!0-9]*) continue ;; esac
        _d=$(( _x > _want ? _x - _want : _want - _x ))
        if [ "$_d" -lt "$_db" ]; then _db=$_d; _best=$_x; fi
    done
    printf '%s' "${_best:-$_want}"
}

# ---------- 原值备份 ----------
freq_backup() {
    for p in 0 2 5 7; do
        [ -f "$STATE/freq_max.$p.orig" ] || cat "$BASE/policy$p/scaling_max_freq" > "$STATE/freq_max.$p.orig" 2>/dev/null
        [ -f "$STATE/freq_min.$p.orig" ] || cat "$BASE/policy$p/scaling_min_freq" > "$STATE/freq_min.$p.orig" 2>/dev/null
        # target_loads 原值（本机原厂为 0），开关关闭/退出游戏时写回
        [ -f "$STATE/freq_tl.$p.orig" ] || cat "$BASE/policy$p/walt/target_loads" > "$STATE/freq_tl.$p.orig" 2>/dev/null
    done
}

# ---------- 是否接管：档位非 default 即启用（档位本身就是开关）----------
freq_enabled() {
    case "$(cfg FREQ_PROFILE default)" in
        default|'') return 1 ;;
        *) return 0 ;;
    esac
}

# ---------- 当前档位目标值 ----------
freq_vals() {
    case "$(cfg FREQ_PROFILE default)" in
        powersave)   P0=$(cfg FREQ_PS_P0 1248000); P2=$(cfg FREQ_PS_P2 1612800); P5=$(cfg FREQ_PS_P5 1075200); P7=$(cfg FREQ_PS_P7 2112000)
                     L0=$(cfg FREQ_PS_L0 364800);  L2=$(cfg FREQ_PS_L2 499200);  L5=$(cfg FREQ_PS_L5 499200);  L7=$(cfg FREQ_PS_L7 787200) ;;
        performance) P0=$(cfg FREQ_PF_P0 1804800); P2=$(cfg FREQ_PF_P2 2841600); P5=$(cfg FREQ_PF_P5 1675200); P7=$(cfg FREQ_PF_P7 2995200)
                     L0=$(cfg FREQ_PF_L0 1017600); L2=$(cfg FREQ_PF_L2 1075200); L5=$(cfg FREQ_PF_L5 960000);  L7=$(cfg FREQ_PF_L7 1017600) ;;
        fast)        P0=$(cfg FREQ_FT_P0 1804800); P2=$(cfg FREQ_FT_P2 2956800); P5=$(cfg FREQ_FT_P5 2572800); P7=$(cfg FREQ_FT_P7 3052800)
                     L0=$(cfg FREQ_FT_L0 1017600); L2=$(cfg FREQ_FT_L2 1286400); L5=$(cfg FREQ_FT_L5 1286400); L7=$(cfg FREQ_FT_L7 1593600) ;;
        *)           P0=$(cfg FREQ_BL_P0 1804800); P2=$(cfg FREQ_BL_P2 2438400); P5=$(cfg FREQ_BL_P5 1675200); P7=$(cfg FREQ_BL_P7 2630400)
                     L0=$(cfg FREQ_BL_L0 787200);  L2=$(cfg FREQ_BL_L2 729600);  L5=$(cfg FREQ_BL_L5 729600);  L7=$(cfg FREQ_BL_L7 787200) ;;
    esac
}

# ---------- 应用频率：game=当前档位目标 / normal=还原原厂 ----------
freq_apply_freq() {
    _mode=$1
    freq_vals
    _log=""
    for p in 0 2 5 7; do
        eval _want=\$P$p
        if [ "$_mode" = game ]; then
            _t=$(freq_nearest "$p" "$_want")
            # 跟随系统墙（只压不抬）：绝不把频率顶到系统当前上限之上。
            _cur=$(cat "$BASE/policy$p/scaling_max_freq" 2>/dev/null)
            case "$_cur" in
                ''|*[!0-9]*) ;;
                *) [ "$_t" -gt "$_cur" ] 2>/dev/null && _t=$_cur ;;
            esac
            eval _lo=\$L$p
        else
            _t=$(cat "$STATE/freq_max.$p.orig" 2>/dev/null)
            _lo=$(cat "$STATE/freq_min.$p.orig" 2>/dev/null)
        fi
        [ -z "$_t" ] && continue
        printf '%s' "$_t" > "$BASE/policy$p/scaling_max_freq" 2>/dev/null || log freq "写 max p$p 失败"
        [ -n "$_lo" ] && printf '%s' "$_lo" > "$BASE/policy$p/scaling_min_freq" 2>/dev/null
        _log="$_log p$p=$_t"
    done
    log freq "freq $_mode:$(cfg FREQ_PROFILE default):$_log"
}

# ---------- target_loads 升频曲线（可选，默认关）----------
# 配置值用下划线代替空格（避开 conf_bulk 的 eval 引号问题），写入时还原成空格。
# 内核会按当前 scaling_max_freq 比例缩放写入值（自动跟随系统墙），所以写低不写高。
freq_tl_vals() {
    case "$(cfg FREQ_PROFILE default)" in
        powersave)   TL0=$(cfg FREQ_TL_PS_P0 80_1248000:90); TL2=$(cfg FREQ_TL_PS_P2 80_960000:85_1612800:90); TL5=$(cfg FREQ_TL_PS_P5 80_960000:85_1612800:90); TL7=$(cfg FREQ_TL_PS_P7 80_902400:85_1708800:90) ;;
        performance) TL0=$(cfg FREQ_TL_PF_P0 80_1574400:90); TL2=$(cfg FREQ_TL_PF_P2 80_1708800:85_2131200:90); TL5=$(cfg FREQ_TL_PF_P5 80_1708800:85_2131200:90); TL7=$(cfg FREQ_TL_PF_P7 80_1708800:85_2112000:90) ;;
        fast)        TL0=$(cfg FREQ_TL_FT_P0 80_1689600:85); TL2=$(cfg FREQ_TL_FT_P2 80_2131200:85); TL5=$(cfg FREQ_TL_FT_P5 80_2131200:85); TL7=$(cfg FREQ_TL_FT_P7 80_2112000:85) ;;
        *)           TL0=$(cfg FREQ_TL_BL_P0 80_1574400:90); TL2=$(cfg FREQ_TL_BL_P2 80_1708800:85_2131200:90); TL5=$(cfg FREQ_TL_BL_P5 80_1708800:85_2131200:90); TL7=$(cfg FREQ_TL_BL_P7 80_1708800:85_2112000:90) ;;
    esac
}

# 写入 target_loads：$1=game 用档位曲线 / 其它=还原备份原值
freq_apply_tl() {
    # 只有 game 写入受开关约束；restore 必须无视开关执行——
    # 因为关开关时配置已被写成 0，若这里也查开关就会跳过还原、留下残留曲线。
    [ "$1" = game ] && [ "$(cfg ENABLE_TARGET_LOADS 0)" != 1 ] && return 0
    freq_tl_vals
    _tl_log=""
    for p in 0 2 5 7; do
        _f="$BASE/policy$p/walt/target_loads"
        [ -e "$_f" ] || continue
        if [ "$1" = game ]; then
            eval _tv=\$TL$p
            [ -z "$_tv" ] && continue
            printf '%s' "$_tv" | tr '_' ' ' > "$_f" 2>/dev/null || log freq "写 tl p$p 失败"
            _tl_log="$_tl_log p$p=$_tv"
        else
            [ -f "$STATE/freq_tl.$p.orig" ] && cat "$STATE/freq_tl.$p.orig" > "$_f" 2>/dev/null
        fi
    done
    [ -n "$_tl_log" ] && log freq "target_loads game:$(cfg FREQ_PROFILE default):$_tl_log"
}

# ---------- 游戏前台检测：输出包名，返回值表示是否游戏 ----------
freq_foreground_pkg() {
    # r4：共享缓存（state/fg，TTL 3s；灭屏 30s），不再每个守护各自 dumpsys
    fg_pkg_get 3
}

freq_is_game() {
    _pkg=$(freq_foreground_pkg)
    [ -n "$_pkg" ] || return 1
    case "$_pkg" in
        com.tencent.tmgp.*|com.miHoYo.*|com.HoYoverse.*|com.kurogame.*|com.netease.dwrg*|com.pubg.*|com.tencent.ig|com.garena.game.*|com.levelinfinite.sgame*|com.microsoft.minecraft*|com.riotgames.*) return 0 ;;
    esac
    # 统一名单：threads.conf 游戏段 + FREQ_GAME_PKGS
    _list="$(cfg FREQ_GAME_PKGS '')"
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
            [ "$_tp" = "$_pkg" ] && return 0
        done < "$_tconf"
    fi
    case ",$_list," in *",$_pkg,"*) return 0 ;; esac
    return 1
}

# ---------- 应用/还原/状态 ----------
freq_apply() {
    freq_backup
    if freq_enabled; then
        if freq_is_game; then
            freq_apply_freq game; freq_apply_tl game
        else
            freq_apply_freq normal; freq_apply_tl restore
        fi
    else
        freq_apply_freq normal
        freq_apply_tl restore
    fi
}

freq_restore() {
    for p in 0 2 5 7; do
        [ -f "$STATE/freq_max.$p.orig" ] && cat "$STATE/freq_max.$p.orig" > "$BASE/policy$p/scaling_max_freq" 2>/dev/null
        [ -f "$STATE/freq_min.$p.orig" ] && cat "$STATE/freq_min.$p.orig" > "$BASE/policy$p/scaling_min_freq" 2>/dev/null
        [ -f "$STATE/freq_tl.$p.orig" ] && cat "$STATE/freq_tl.$p.orig" > "$BASE/policy$p/walt/target_loads" 2>/dev/null
    done
    log freq "restore 完成"
}

freq_status() {
    _prof=$(cfg FREQ_PROFILE default)
    _tl=$(cfg ENABLE_TARGET_LOADS 0)
    echo "=== CPU 内联调频 ==="
    echo "档位       : $_prof"
    echo "升频曲线   : $_tl ($([ "$_tl" = 1 ] && echo 开 || echo 关))"
    echo ""
    freq_vals
    echo "目标上限   : P0=$P0 P2=$P2 P5=$P5 P7=$P7"
    for p in 0 2 5 7; do
        echo -n "policy$p   : max=$(cat $BASE/policy$p/scaling_max_freq 2>/dev/null) "
        echo    "min=$(cat $BASE/policy$p/scaling_min_freq 2>/dev/null) tl=$(cat $BASE/policy$p/walt/target_loads 2>/dev/null)"
    done
    echo -n "当前前台   : "; freq_foreground_pkg
    echo ""
}

# ---------- 守护：游戏进出切档 ----------
freq_daemon_init() {
    log freq "daemon start profile=$(cfg FREQ_PROFILE default) poll=$(cfg FREQ_POLL_SEC 2)s"
    freq_backup
    _FRQ_INGAME=0
    _FRQ_OFF=0
    return 0
}

freq_tick() {
    if freq_enabled; then
        if freq_is_game; then
            _FRQ_OFF=0
            if [ "$_FRQ_INGAME" = 0 ]; then
                _FRQ_INGAME=1
                freq_apply_freq game
                freq_apply_tl game
            fi
        else
            # 退出滞后：连续 20 秒非游戏才还原，避免瞬态事件反复切档
            if [ "$_FRQ_INGAME" = 1 ]; then
                _FRQ_OFF=$((_FRQ_OFF + 1))
                if [ "$_FRQ_OFF" -ge 10 ]; then
                    _FRQ_INGAME=0
                    _FRQ_OFF=0
                    freq_apply_freq normal
                    freq_apply_tl restore
                fi
            fi
        fi
        if screen_is_on; then
            _FRQ_NEXT=$(( $(_poll_now) + $(cfg FREQ_POLL_SEC 2) ))
        else
            _FRQ_NEXT=$(( $(_poll_now) + 30 ))
        fi
    else
        _FRQ_NEXT=$(( $(_poll_now) + 5 ))
    fi
}
