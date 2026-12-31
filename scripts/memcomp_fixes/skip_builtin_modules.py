#!/usr/bin/env python3
"""短路弃载 zram/zsmalloc（6.1 适配版）。

memcomp 的 Kconfig `select ZSMALLOC` 强制内建 zsmalloc，HyperOS 第一阶段 init
仍会从 vendor ramdisk / system_dlkm 加载 zsmalloc.ko / zram.ko，内核内建同名模块
导致 "exports duplicate symbol" 失败，而 HyperOS init 把任意模块装载失败视为致命
错误（exit 127）-> 开机卡屏 / recovery 卡死。

6.1 的两个 syscall（init_module / finit_module）都汇聚到 load_module(info)，
info->name 在 setup_load_info 之后是模块名（不含 .ko 后缀），因此在 blacklisted
检查之前短路一次即可覆盖两条装载路径。

参照 omajili-manbu/Xiaomi_Rodin_Kernel_Enhance commit 5ee22953（rodin 的
zram/zsmalloc/mkp 短路弃载，仅保留 zram/zsmalloc，锚点按 6.1 结构重定位）。

用法：python3 skip_builtin_modules.py <path/to/kernel/module/main.c>
"""
import sys


def main():
    p = sys.argv[1]
    src = open(p).read()

    # 1. 在 load_module 定义之前插入 skip 函数
    anchor_func = 'static int load_module(struct load_info *info, const char __user *uargs,'
    funcs = '''
static bool houji_skip_module_name(const char *name, size_t len)
{
	if (!name)
		return false;
	if (len == 4 && !memcmp(name, "zram", 4))
		return true;
	if (len == 8 && !memcmp(name, "zsmalloc", 8))
		return true;
	return false;
}

static bool houji_skip_named_module(const char *name)
{
	if (!name || !houji_skip_module_name(name, strlen(name)))
		return false;
	pr_info("memcomp: skipping external module %s (handled in-kernel)\\n", name);
	return true;
}

'''
    assert src.count(anchor_func) == 1, "load_module 定义锚点不唯一: %d" % src.count(anchor_func)
    src = src.replace(anchor_func, funcs + anchor_func, 1)

    # 2. 在 blacklisted 检查之前短路（info->name 此处已由 setup_load_info 设置）
    anchor_check = 'if (blacklisted(info->name)) {'
    assert src.count(anchor_check) == 1, "blacklisted 检查锚点不唯一: %d" % src.count(anchor_check)
    src = src.replace(
        anchor_check,
        'if (houji_skip_named_module(info->name)) {\n\t\terr = -EEXIST;\n\t\tgoto free_copy;\n\t}\n\n\t' + anchor_check,
        1,
    )

    open(p, 'w').write(src)
    print("houji: 短路弃载 zram/zsmalloc 模块装载已注入")


if __name__ == '__main__':
    main()
