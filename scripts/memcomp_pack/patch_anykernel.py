#!/usr/bin/env python3
"""把 AnyKernel3 的 anykernel.sh 引导流程从 split_boot/flash_boot 改为
直接刷预打包的 boot.img（boot_tool 基于原厂镜像重打包，单刷 boot，不动 vendor_boot）。

适用：GKI 无 ramdisk 的 boot（我们的 houji 场景）。原引导块：
    split_boot
    <空行>
    if [ -f "$SPLITIMG/ramdisk.cpio" ]; then
        unpack_ramdisk
        write_boot
    else
        flash_boot
    fi
替换为仅 flash_generic boot（读 AKHOME 下 boot.img）；vendor_boot 原封不动，由内核 load_module() 对 zram/zsmalloc 返回 -EEXIST 兜底。
不匹配则报错退出（不静默），避免误改。
"""
import sys

OLD = '''split_boot

if [ -f "$SPLITIMG/ramdisk.cpio" ]; then
    unpack_ramdisk
    write_boot
else
    flash_boot
fi'''

NEW = '''# memcomp: 直接刷预打包的 boot.img（单刷 boot；vendor_boot 原封不动）
ui_print " " "memcomp: flashing prebuilt boot.img (single-boot, vendor_boot untouched)"
flash_generic boot'''


def main():
    p = sys.argv[1]
    s = open(p, encoding="utf-8").read()
    if "flash_generic boot" in s and "flash_generic vendor_boot" not in s:
        print("[*] anykernel.sh 已含 flash_generic boot/vendor_boot，跳过")
        return 0
    if OLD not in s:
        sys.stderr.write("[err] anykernel.sh 引导块锚点未找到，拒绝修改\n")
        return 2
    s = s.replace(OLD, NEW, 1)
    open(p, "w", encoding="utf-8").write(s)
    print("[+] anykernel.sh 已改为仅 flash_generic boot（单刷 boot）")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
