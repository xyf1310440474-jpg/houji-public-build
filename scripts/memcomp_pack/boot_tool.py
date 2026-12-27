#!/usr/bin/env python3
"""Inspect and repack Android boot / vendor_boot images (header v3/v4)."""

from __future__ import annotations

import argparse
import shutil
import struct
import subprocess
from pathlib import Path


def align(value: int, boundary: int) -> int:
    return (value + boundary - 1) // boundary * boundary


# --------------------------------------------------------------------------
# vendor_boot
# --------------------------------------------------------------------------
VB_MAGIC = b"VNDRBOOT"


def vb_parse(data: bytes) -> dict:
    if data[:8] != VB_MAGIC:
        raise SystemExit("not a vendor_boot image")
    version, page, kernel_addr, ramdisk_addr, vrd_size = struct.unpack_from(
        "<5I", data, 8
    )
    cmdline = data[28:2076]
    (tags_addr,) = struct.unpack_from("<I", data, 2076)
    header_size, dtb_size = struct.unpack_from("<II", data, 2096)
    (dtb_addr,) = struct.unpack_from("<Q", data, 2104)
    table_size, table_num, table_entry_size, bootconfig_size = struct.unpack_from(
        "<4I", data, 2112
    )

    off = page
    vrd = data[off:off + vrd_size]
    off += align(vrd_size, page)
    dtb = data[off:off + dtb_size]
    off += align(dtb_size, page)
    table = data[off:off + table_size]
    off += align(table_size, page)
    bootconfig = data[off:off + bootconfig_size]
    off += align(bootconfig_size, page)

    entries = []
    for index in range(table_num):
        base = index * table_entry_size
        size, offset, rtype = struct.unpack_from("<3I", table, base)
        rname = table[base + 12:base + 44].split(b"\0", 1)[0].decode()
        entries.append(
            {"index": index, "size": size, "offset": offset, "type": rtype, "name": rname}
        )

    return {
        "version": version,
        "page": page,
        "kernel_addr": kernel_addr,
        "ramdisk_addr": ramdisk_addr,
        "vrd_size": vrd_size,
        "cmdline": cmdline,
        "tags_addr": tags_addr,
        "header_size": header_size,
        "dtb_size": dtb_size,
        "dtb_addr": dtb_addr,
        "table_size": table_size,
        "table_num": table_num,
        "table_entry_size": table_entry_size,
        "bootconfig_size": bootconfig_size,
        "vrd": vrd,
        "dtb": dtb,
        "table": bytearray(table),
        "bootconfig": bootconfig,
        "payload_end": off,
        "entries": entries,
    }


# --------------------------------------------------------------------------
# cpio (newc)
# --------------------------------------------------------------------------
CPIO_MAGICS = (b"070701", b"070702")
LZ4_LEGACY_MAGIC = b"\x02\x21\x4c\x18"
REMOVED_MODULES = {"zram.ko", "zsmalloc.ko"}
MODULE_TEXTS = {"modules.load", "modules.load.recovery", "modules.dep"}


def _wsl_path(path: Path) -> str:
    resolved = path.resolve()
    drive = resolved.drive.rstrip(":").lower()
    rest = str(resolved)[len(resolved.drive):].replace("\\", "/")
    return f"/mnt/{drive}{rest}"


def _lz4(args: list[str], src: Path, dst: Path) -> None:
    native = shutil.which("lz4")
    if native:
        cmd = [native, *args, "-f", str(src), str(dst)]
    else:
        cmd = ["wsl.exe", "-d", "Ubuntu", "--", "lz4", *args, "-f",
               _wsl_path(src), _wsl_path(dst)]
    try:
        result = subprocess.run(cmd, capture_output=True, text=True)
    except FileNotFoundError as exc:
        raise SystemExit(
            "lz4 not found; install lz4, or use WSL on Windows"
        ) from exc
    if result.returncode != 0:
        raise SystemExit(f"lz4 {args} failed: {result.stderr.strip()}")


def lz4_legacy_decompress(data: bytes, tmp: Path) -> bytes:
    src = tmp / "vrd.lz4"
    dst = tmp / "vrd.cpio"
    src.write_bytes(data)
    _lz4(["-d"], src, dst)
    return dst.read_bytes()


def lz4_legacy_compress(data: bytes, tmp: Path) -> bytes:
    src = tmp / "raw.cpio"
    dst = tmp / "new.lz4"
    src.write_bytes(data)
    _lz4(["-l", "-12"], src, dst)
    out = dst.read_bytes()
    if out[:4] != LZ4_LEGACY_MAGIC:
        raise SystemExit(f"unexpected lz4 frame magic: {out[:4]!r}")
    return out


def cpio_parse(buf: bytes) -> list[dict]:
    entries: list[dict] = []
    pos = 0
    while True:
        if buf[pos:pos + 6] not in CPIO_MAGICS:
            raise SystemExit(f"bad cpio magic at {pos}: {buf[pos:pos + 6]!r}")
        raw = buf[pos:pos + 110]
        fields = [int(raw[6 + 8 * i:14 + 8 * i], 16) for i in range(13)]
        namesize, filesize = fields[11], fields[6]
        name = buf[pos + 110:pos + 110 + namesize - 1]
        data_start = align(pos + 110 + namesize, 4)
        data = buf[data_start:data_start + filesize]
        entries.append(
            {"raw": raw, "name": name, "data": data, "size": filesize}
        )
        pos = align(data_start + filesize, 4)
        if name == b"TRAILER!!!":
            break
    return entries


def cpio_build(entries: list[dict]) -> bytes:
    out = bytearray()
    for entry in entries:
        data = entry["data"] if entry["data"] is not None else b""
        raw = bytearray(entry["raw"])
        if len(data) != entry["size"]:
            raw[6 + 8 * 6:14 + 8 * 6] = f"{len(data):08X}".encode()
        name = entry["name"]
        name_field = name + b"\0"
        out += raw
        out += name_field
        # newc pads header+name as one unit to a 4-byte boundary; the 110-byte
        # header is not aligned on its own.
        head = len(raw) + len(name_field)
        out += b"\0" * (align(head, 4) - head)
        out += data
        out += b"\0" * (align(len(data), 4) - len(data))
    return bytes(out)


def rewrite_text(base: str, data: bytes) -> bytes:
    text = data.decode("utf-8", "surrogateescape")
    kept = []
    for line in text.splitlines(keepends=True):
        stripped = line.strip()
        if base == "modules.dep" and ":" in stripped:
            left, _, right = stripped.partition(":")
            if Path(left.strip()).name in REMOVED_MODULES:
                continue
            deps = [d for d in right.split() if Path(d).name not in REMOVED_MODULES]
            kept.append(left + ":" + (" " + " ".join(deps) if deps else "") + "\n")
            continue
        if stripped in REMOVED_MODULES:
            continue
        kept.append(line)
    return "".join(kept).encode("utf-8", "surrogateescape")


def strip_modules(cpio: bytes) -> tuple[bytes, dict]:
    entries = cpio_parse(cpio)
    stats = {"before": len(entries), "removed": [], "rewritten": []}
    kept = []
    for entry in entries:
        base = entry["name"].rsplit(b"/", 1)[-1].decode()
        if base in REMOVED_MODULES:
            stats["removed"].append(entry["name"].decode())
            continue
        if base in MODULE_TEXTS and b"modules/" in entry["name"]:
            new = rewrite_text(base, entry["data"])
            if new != entry["data"]:
                stats["rewritten"].append(entry["name"].decode())
                entry = dict(entry, data=new)
        kept.append(entry)
    stats["after"] = len(kept)
    return cpio_build(kept), stats


# --------------------------------------------------------------------------
# boot
# --------------------------------------------------------------------------
BOOT_MAGIC = b"ANDROID!"
BOOT_PAGE = 4096


def boot_parse(data: bytes) -> dict:
    if data[:8] != BOOT_MAGIC:
        raise SystemExit("not a boot image")
    kernel_size, ramdisk_size, os_version, header_size = struct.unpack_from(
        "<4I", data, 8
    )
    (version,) = struct.unpack_from("<I", data, 40)
    cmdline = data[44:44 + 1536]
    signature_size = 0
    if version >= 4:
        (signature_size,) = struct.unpack_from("<I", data, 1580)
    off = BOOT_PAGE
    kernel = data[off:off + kernel_size]
    off += align(kernel_size, BOOT_PAGE)
    ramdisk = data[off:off + ramdisk_size]
    off += align(ramdisk_size, BOOT_PAGE)
    signature = data[off:off + signature_size] if signature_size else b""
    return {
        "version": version,
        "header_size": header_size,
        "os_version": os_version,
        "cmdline": cmdline,
        "signature_size": signature_size,
        "kernel": kernel,
        "ramdisk": ramdisk,
        "signature": signature,
        "payload_end": align(off + signature_size, BOOT_PAGE),
    }


def boot_build(hdr: dict, kernel: bytes, ramdisk: bytes,
               base_header: bytes | None = None) -> bytes:
    page = BOOT_PAGE
    header = bytearray(base_header[:page]) if base_header else bytearray(page)
    header[0:8] = BOOT_MAGIC
    struct.pack_into("<I", header, 8, len(kernel))
    struct.pack_into("<I", header, 12, len(ramdisk))
    struct.pack_into("<I", header, 16, hdr["os_version"])
    struct.pack_into("<I", header, 20, hdr["header_size"])
    struct.pack_into("<I", header, 40, hdr["version"])
    header[44:44 + len(hdr["cmdline"])] = hdr["cmdline"]
    if hdr["version"] >= 4:
        struct.pack_into("<I", header, 1580, hdr["signature_size"])

    out = bytearray(header)
    out += kernel
    out += b"\0" * (align(len(kernel), page) - len(kernel))
    out += ramdisk
    out += b"\0" * (align(len(ramdisk), page) - len(ramdisk))
    if hdr["signature_size"]:
        out += hdr["signature"]
        out += b"\0" * (align(hdr["signature_size"], page) - hdr["signature_size"])
    return bytes(out)


AVB_FOOTER_SIZE = 64


def avb_footer_parse(data: bytes) -> dict | None:
    off = len(data) - AVB_FOOTER_SIZE
    if off < 0 or data[off:off + 4] != b"AVBf":
        return None
    major, minor = struct.unpack_from(">II", data, off + 4)
    original, vb_off, vb_size = struct.unpack_from(">QQQ", data, off + 12)
    return {
        "offset": off,
        "major": major,
        "minor": minor,
        "original_image_size": original,
        "vbmeta_offset": vb_off,
        "vbmeta_size": vb_size,
    }


def avb_footer_build(original: int, vb_off: int, vb_size: int) -> bytes:
    footer = struct.pack(">4sIIQQQ", b"AVBf", 1, 0, original, vb_off, vb_size)
    return footer + b"\0" * (AVB_FOOTER_SIZE - len(footer))


# --------------------------------------------------------------------------
# commands
# --------------------------------------------------------------------------
def cmd_info(args: argparse.Namespace) -> int:
    for arg in args.images:
        data = Path(arg).read_bytes()
        print(f"=== {Path(arg).name}  size={len(data)}")
        if data[:8] == VB_MAGIC:
            hdr = vb_parse(data)
            print(
                f"  vendor_boot v{hdr['version']} page={hdr['page']} "
                f"header_size={hdr['header_size']} vrd={hdr['vrd_size']} "
                f"dtb={hdr['dtb_size']} table={hdr['table_size']}"
                f"/{hdr['table_num']}x{hdr['table_entry_size']} "
                f"bootconfig={hdr['bootconfig_size']} payload_end={hdr['payload_end']}"
            )
            for entry in hdr["entries"]:
                print(f"  fragment {entry}")
            print(f"  ramdisk head={hdr['vrd'][:6]!r}")
        elif data[:8] == BOOT_MAGIC:
            hdr = boot_parse(data)
            print(
                f"  boot v{hdr['version']} header_size={hdr['header_size']} "
                f"kernel={len(hdr['kernel'])} ramdisk={len(hdr['ramdisk'])} "
                f"signature={hdr['signature_size']} payload_end={hdr['payload_end']}"
            )
            print(f"  ramdisk head={hdr['ramdisk'][:8]!r}")
            footer = avb_footer_parse(data)
            print(f"  avb footer: {footer}")
        else:
            print("  unknown format")
    return 0


def cmd_vendor_repack(args: argparse.Namespace) -> int:
    raw = Path(args.src).read_bytes()
    hdr = vb_parse(raw)
    if len(hdr["entries"]) != 1:
        raise SystemExit(f"expected 1 ramdisk fragment, got {len(hdr['entries'])}")

    tmp = Path(args.out).parent / "lz4tmp"
    tmp.mkdir(parents=True, exist_ok=True)
    compressed = hdr["vrd"][:4] == LZ4_LEGACY_MAGIC
    print(f"vendor ramdisk compressed={compressed} head={hdr['vrd'][:4]!r}")
    cpio = lz4_legacy_decompress(hdr["vrd"], tmp) if compressed else hdr["vrd"]
    print(f"cpio head={cpio[:6]!r} size={len(cpio)}")

    new_cpio, stats = strip_modules(cpio)
    print(f"cpio entries {stats['before']} -> {stats['after']}")
    print(f"removed: {stats['removed']}")
    print(f"rewritten: {stats['rewritten']}")
    print(f"cpio size {len(cpio)} -> {len(new_cpio)}")

    new_vrd = lz4_legacy_compress(new_cpio, tmp) if compressed else new_cpio
    if compressed:
        if lz4_legacy_decompress(new_vrd, tmp) != new_cpio:
            raise SystemExit("lz4 round-trip mismatch")
    print(f"vendor ramdisk {len(hdr['vrd'])} -> {len(new_vrd)}")

    page = hdr["page"]
    header = bytearray(raw[:page])
    struct.pack_into("<I", header, 24, len(new_vrd))

    table = bytearray(hdr["table"])
    struct.pack_into("<I", table, 0, len(new_vrd))
    struct.pack_into("<I", table, 4, 0)

    payload = bytearray(header)
    payload += new_vrd
    payload += b"\0" * (align(len(new_vrd), page) - len(new_vrd))
    payload += hdr["dtb"]
    payload += b"\0" * (align(hdr["dtb_size"], page) - hdr["dtb_size"])
    payload += table
    payload += b"\0" * (align(len(table), page) - len(table))
    payload += hdr["bootconfig"]
    payload += b"\0" * (align(hdr["bootconfig_size"], page) - hdr["bootconfig_size"])

    if len(payload) > hdr["payload_end"]:
        raise SystemExit(
            f"payload grew past stock AVB offset {hdr['payload_end']}: {len(payload)}"
        )
    payload += b"\0" * (hdr["payload_end"] - len(payload))
    payload += raw[hdr["payload_end"]:]

    out = Path(args.out)
    out.write_bytes(bytes(payload))
    print(f"wrote {out} size={len(payload)} (stock {len(raw)})")

    check = vb_parse(payload)
    print(f"verify: vrd={check['vrd_size']} table={check['entries']}")
    check_cpio = (
        lz4_legacy_decompress(check["vrd"], tmp)
        if check["vrd"][:4] == LZ4_LEGACY_MAGIC
        else check["vrd"]
    )
    _, stats2 = strip_modules(check_cpio)
    print(f"verify: cpio entries={stats2['before']} removed={stats2['removed']}")
    print(
        f"verify: avb region identical="
        f"{payload[hdr['payload_end']:] == raw[hdr['payload_end']:]}"
    )
    return 0


def cmd_boot_repack(args: argparse.Namespace) -> int:
    raw = Path(args.src).read_bytes()
    hdr = boot_parse(raw)
    kernel = Path(args.kernel).read_bytes()
    if args.cmdline:
        cmdline = args.cmdline.encode() + b"\0"
        if len(cmdline) > 1536:
            raise SystemExit("cmdline too long")
        hdr["cmdline"] = cmdline + b"\0" * (1536 - len(cmdline))
    print(
        f"stock: v{hdr['version']} kernel={len(hdr['kernel'])} "
        f"ramdisk={len(hdr['ramdisk'])} sig={hdr['signature_size']} "
        f"payload_end={hdr['payload_end']}"
    )
    print(f"new kernel: {len(kernel)}")
    base = boot_build(hdr, kernel, hdr["ramdisk"], raw[:BOOT_PAGE])
    footer = avb_footer_parse(raw)
    if footer:
        vb_size = footer["vbmeta_size"]
        blob = raw[footer["vbmeta_offset"]:footer["vbmeta_offset"] + vb_size]
        if blob[:4] != b"AVB0":
            raise SystemExit("stock vbmeta blob missing AVB0 magic")
        vb_off = len(base)
        image = bytearray(base)
        image += blob
        if len(image) > len(raw) - AVB_FOOTER_SIZE:
            raise SystemExit("payload + vbmeta exceeds partition size")
        image += b"\0" * (len(raw) - AVB_FOOTER_SIZE - len(image))
        image += avb_footer_build(vb_off + len(blob), vb_off, len(blob))
        print(
            f"avb: blob {len(blob)} at 0x{vb_off:x}, "
            f"original=0x{vb_off + len(blob):x}"
        )
    else:
        image = bytearray(base)
        if len(image) > len(raw):
            raise SystemExit("boot payload grew past stock image size")
        image += b"\0" * (len(raw) - len(image))
    out = Path(args.out)
    out.write_bytes(image)
    check = boot_parse(image)
    print(f"wrote {out} size={len(image)}")
    print(
        f"verify: v{check['version']} kernel={len(check['kernel'])} "
        f"ramdisk={len(check['ramdisk'])} sig={check['signature_size']}"
    )
    print(f"verify: avb footer={avb_footer_parse(image)}")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="cmd", required=True)

    info = sub.add_parser("info")
    info.add_argument("images", nargs="+")
    info.set_defaults(func=cmd_info)

    vr = sub.add_parser("vendor-repack")
    vr.add_argument("--src", required=True)
    vr.add_argument("--out", required=True)
    vr.set_defaults(func=cmd_vendor_repack)

    br = sub.add_parser("boot-repack")
    br.add_argument("--src", required=True)
    br.add_argument("--kernel", required=True)
    br.add_argument("--out", required=True)
    br.add_argument("--cmdline", default="")
    br.set_defaults(func=cmd_boot_repack)

    args = parser.parse_args()
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())
