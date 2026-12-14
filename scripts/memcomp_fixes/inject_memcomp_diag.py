#!/usr/bin/env python3
"""为 memcomp 注入「自写磁盘日志」诊断代码。

问题背景：mtdoops 实测抓不到 panic（只有普通重启记录）；pstore 在 RAM 里重启即失。
唯一可靠的办法：memcomp 自己在每个关键步骤把进度直接写进 /data 文件，
这样卡屏前写到哪一步一目了然，重启后文件还在。

做法：
  1. 在 mm/memcomp.c 里插入 mc_diag_log() —— 用 filp_open + kernel_write 直写
  2. 在关键节点插调用：init 入口/完成、select_worker、memcomp_start 各阶段、sysfs
  3. 每条带时间戳 + 序号，卡屏时能看出最后执行到哪

用法: python3 inject_memcomp_diag.py <path/to/mm/memcomp.c>
"""
import sys

DIAG_FUNC = r'''
/* ===== houji diag: 自写磁盘日志（不依赖 MTD/pstore，卡屏前落盘）===== */
static struct file *mc_diag_fp;
static atomic_t mc_diag_seq = ATOMIC_INIT(0);

static void mc_diag_stage(const char *stage)
{
	char buf[128];
	int len;

	if (!mc_diag_fp)
		return;
	len = snprintf(buf, sizeof(buf), "[%5u] %s\n",
		       atomic_inc_return(&mc_diag_seq), stage);
	if (len > 0 && len < (int)sizeof(buf))
		kernel_write(mc_diag_fp, buf, len, &mc_diag_fp->f_pos);
}

static void mc_diag_open(void)
{
	if (mc_diag_fp)
		return;
	/* O_WRONLY|O_CREAT|O_TRUNC：每次开机覆盖，只留本次启动记录 */
	mc_diag_fp = filp_open("/data/memcomp-boot.log",
			       O_WRONLY | O_CREAT | O_TRUNC, 0644);
	if (IS_ERR(mc_diag_fp)) {
		pr_warn("memcomp-diag: cannot open /data log (%ld)\n",
			PTR_ERR(mc_diag_fp));
		mc_diag_fp = NULL;
		return;
	}
	mc_diag_stage("=== memcomp diag start ===");
}
/* ===== diag end ===== */

'''

# 各插入点：(锚点, 插入内容, 说明)
INSERTS = [
    # 1. memcomp_init 入口
    (
        '\tint ret;\n\n\tBUILD_BUG_ON(MAX_NUMNODES > U16_MAX);',
        '\tint ret;\n\n\tmc_diag_open();\n\tmc_diag_stage("init enter");\n\n\tBUILD_BUG_ON(MAX_NUMNODES > U16_MAX);',
        'init 入口（声明后）'
    ),
    # 2. memcomp_init 结尾（return 0 之前）
    (
        '\t/* A compressor that is already there is set up before this returns. */\n\tmemcomp_select_worker(&memcomp_select.work.work);\n\treturn 0;',
        '\t/* A compressor that is already there is set up before this returns. */\n\tmc_diag_stage("init: calling select_worker");\n\tmemcomp_select_worker(&memcomp_select.work.work);\n\tmc_diag_stage("init done");\n\treturn 0;',
        'init 完成'
    ),
    # 3. select_worker 入口
    (
        'static void memcomp_select_worker(struct work_struct *work)\n{\n\tstruct memcomp_compressor_select *select;\n\tunsigned long now;',
        'static void memcomp_select_worker(struct work_struct *work)\n{\n\tstruct memcomp_compressor_select *select;\n\tunsigned long now;\n\n\tmc_diag_stage("select_worker enter");',
        'select_worker 入口'
    ),
    # 4. memcomp_start 入口
    (
        'static int memcomp_start(void)\n{\n\tunsigned int target_comp_ctxs;\n\tint ret = -ENOMEM;\n\tint cpu;\n\tint i;',
        'static int memcomp_start(void)\n{\n\tunsigned int target_comp_ctxs;\n\tint ret = -ENOMEM;\n\tint cpu;\n\tint i;\n\n\tmc_diag_stage("memcomp_start enter");',
        'memcomp_start 入口'
    ),
]

def main():
    if len(sys.argv) != 2:
        print("usage: %s <mm/memcomp.c>" % sys.argv[0], file=sys.stderr)
        return 2
    p = sys.argv[1]
    src = open(p, encoding='utf-8', errors='surrogateescape').read()

    # 幂等
    if 'mc_diag_stage' in src:
        print("[SKIP] 诊断代码已注入")
        return 0

    # 0. 确保 <linux/fs.h>（filp_open/kernel_write 需要）
    if '#include <linux/fs.h>' not in src:
        anchor_inc = '#include <linux/gfp.h>'
        if src.count(anchor_inc) == 1:
            src = src.replace(anchor_inc, '#include <linux/fs.h>\n' + anchor_inc, 1)
            print("  [OK] 已补 <linux/fs.h>")

    # 1. 插入函数定义：必须在所有调用点之前（C 要求先声明后使用）。
    #    放到最后一个 #include 之后 —— 否则 memcomp_start(5512) 会先于定义(5799)调用而报错。
    import re as _re
    incs = list(_re.finditer(r'^#include\s*<[^>]+>\s*$', src, _re.M))
    if not incs:
        print("[FAIL] 找不到 include 块")
        return 1
    last_inc_end = incs[-1].end()
    src = src[:last_inc_end] + "\n" + DIAG_FUNC + src[last_inc_end:]
    print("  [OK] 诊断函数已插入到 include 块之后")

    # 逐个插入调用点
    ok = 0
    for old, new, desc in INSERTS:
        if src.count(old) != 1:
            print("  [WARN] %s 锚点不唯一(%d)，跳过" % (desc, src.count(old)))
            continue
        src = src.replace(old, new, 1)
        ok += 1
        print("  [OK] %s 已插桩" % desc)

    open(p, 'w', encoding='utf-8', errors='surrogateescape').write(src)
    print("完成：%d/%d 个插桩点" % (ok, len(INSERTS)))
    return 0

if __name__ == '__main__':
    sys.exit(main())
