#!/system/bin/sh
# 子功能：状态面板（等价于「内核自证」）
# 输出一份纯文本，既能终端看，也能被 WebUI 或 issue 直接贴。
# 前提：内核编了 CONFIG_IKCONFIG + CONFIG_IKCONFIG_PROC，才能从 /proc/config.gz 自证特性。

info_config_check() {
    if [ -r /proc/config.gz ]; then
        echo "配置自证: /proc/config.gz 可读"
        # 解压一次进变量，之后纯 shell 比对。
        # 原来循环里每次都 zcat | grep —— 7 次 zcat 解压同一份 44KB gzip
        # 再各 fork 一个 grep，su 通道下 390ms 全花在重复解压上。
        # 一次 zcat，一趟遍历把所有关心的 CONFIG 标记出来。
        # 上一版是「解压一次存变量 + 每个 key 遍历几千行」，7 个 key
        # 就要扫 7 遍全量字符串，ash 里字符串遍历很贵（实测 545ms）。
        _c_bore=0; _c_susfs=0; _c_adios=0; _c_bfmt=0
        _c_exfat=0; _c_ntfs=0; _c_ikcfg=0
        while IFS= read -r _cl; do
            case "$_cl" in
                'CONFIG_SCHED_BORE=y')     _c_bore=1 ;;
                'CONFIG_KSU_SUSFS=y')      _c_susfs=1 ;;
                'CONFIG_IOSCHED_ADIOS=y')  _c_adios=1 ;;
                'CONFIG_BINFMT_MISC=y')    _c_bfmt=1 ;;
                'CONFIG_EXFAT_FS=y')       _c_exfat=1 ;;
                'CONFIG_NTFS3_FS=y')       _c_ntfs=1 ;;
                'CONFIG_IKCONFIG=y')       _c_ikcfg=1 ;;
            esac
        done <<EOF
$(zcat /proc/config.gz 2>/dev/null)
EOF
        _emit() { if [ "$2" = 1 ]; then printf '  %-20s = y\n' "CONFIG_$1"; else printf '  %-20s = 未启用\n' "CONFIG_$1"; fi; }
        _emit SCHED_BORE    "$_c_bore"
        _emit KSU_SUSFS     "$_c_susfs"
        _emit IOSCHED_ADIOS "$_c_adios"
        _emit BINFMT_MISC   "$_c_bfmt"
        _emit EXFAT_FS      "$_c_exfat"
        _emit NTFS3_FS      "$_c_ntfs"
        _emit IKCONFIG      "$_c_ikcfg"
    else
        echo "配置自证: 无 /proc/config.gz（内核未编 CONFIG_IKCONFIG_PROC，建议补上）"
    fi
}

info_zram() {
    [ -r /sys/block/zram0/mm_stat ] || return 0
    # 一次内建 read 取前两个字段，不要 awk 两遍（两次 fork）
    _orig=""; _compr=""; _zrest=""
    IFS=' ' read -r _orig _compr _zrest < /sys/block/zram0/mm_stat 2>/dev/null
    if is_num "$_orig" && is_num "$_compr" && [ "$_compr" -gt 0 ]; then
        _ratio=$(( _orig / _compr ))
        printf '  %-20s = %s (%sx)\n' zram "orig=$_orig comp=$_compr" "$_ratio"
    fi
    node_get /sys/block/zram0/comp_algorithm
    printf '  %-20s = %s\n' zram_algorithm "$_NG"
}

info_memcomp() {
    [ -r "$MC_ROOT/stat" ] || return 0
    _mc_s=$(cat "$MC_ROOT/stat" 2>/dev/null)
    _mc_c=$(memcomp_current 2>/dev/null) || _mc_c="?"
    # stat 前两列 = 存下的原页字节 / 压缩后字节；awk double 算比，避免 32 位整数溢出
    _mc_r=$(awk '{ printf "%d", ($2 > 0 ? $1 / $2 : 0); exit }' "$MC_ROOT/stat" 2>/dev/null)
    printf '  %-20s = %s (%sx)\n' memcomp "$_mc_s" "${_mc_r:-?}"
    printf '  %-20s = %s\n' memcomp_compressor "$_mc_c"
}

info_status() {
    echo "=== houji-bore tweaks ${MODULE_VER:-?} ==="
    echo "时间   : $(date '+%Y-%m-%d %H:%M:%S')"
    echo "设备   : $(device_label) / Android $(getprop ro.build.version.release 2>/dev/null)"
    echo "平台   : $(getprop ro.board.platform 2>/dev/null)"
    echo "内核   : $(uname -r)"
    echo "配置   : $CONF"
    echo "守护   : gpu=$(daemon_alive gpu && echo run || echo stop) thermal=$(daemon_alive thermal && echo run || echo stop)"
    echo
    bore_status 2>/dev/null
    echo
    gpu_status 2>/dev/null
    echo
    thermal_status 2>/dev/null
    echo
    info_zram
    info_memcomp
    echo
    info_config_check
}

info_write() { info_status > "$DATA_DIR/status.txt" 2>/dev/null; }

# 后台常驻：每分钟刷一次 status.txt。
# 目的不是给人看这个文件，而是给 WebUI 用 —— 页面上「状态」那张卡片
# 每次轮询都要 fork 一整个 shell 跑 tweaks status，su 通道下单次 1.8 秒，
# 4 秒一轮的轮询直接把 WebView 的 JNI 通道占满，用户点开关就卡。
# 改成守护进程在后台慢慢算、写文件，页面只读文件（一次 cat，毫秒级）。
info_daemon() {
    _iv=$(cfg INFO_REFRESH_SEC 60); is_num "$_iv" || _iv=60
    [ "$_iv" -lt 15 ] && _iv=15
    log info "daemon start interval=${_iv}s"
    while :; do
        info_status > "$DATA_DIR/status.txt.tmp" 2>/dev/null &&
            mv -f "$DATA_DIR/status.txt.tmp" "$DATA_DIR/status.txt" 2>/dev/null
        sleep "$_iv"
    done
}
