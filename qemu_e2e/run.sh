#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# run.sh <outdir> <log> "<guest env words>" [memory MB] [swap MB; 0=none]
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
OUT=$1
LOG=$2
ENVW=${3:-}
MEM=${4:-1024}
SWAPMB=${5:-2048}
KIMG=$OUT/arch/x86/boot/bzImage
INITRAMFS=${INITRAMFS:-$HERE/initramfs.gz}
[ -f "$KIMG" ] || { echo "no $KIMG" >&2; exit 1; }
[ -f "$INITRAMFS" ] || { echo "run mkinitramfs.sh first: $INITRAMFS" >&2; exit 1; }
WORK=${WORK_DIR:-$HOME/memcomp-work}
mkdir -p "$WORK" "$(dirname "$LOG")"

QEMU=$(command -v qemu-system-x86_64) || {
    echo "qemu-system-x86_64 not found" >&2
    exit 1
}
start=$(date +%s)
printf '\nguest-console: begin\n' >> "$LOG"
set +e
timeout "${TIMEOUT:-900}" "$QEMU" -m "$MEM" -smp "${SMP:-4}" \
    -kernel "$KIMG" -initrd "$INITRAMFS" \
    -append "console=ttyS0 earlyprintk=serial nokaslr $ENVW" \
    -nographic -no-reboot \
    -enable-kvm -cpu host \
    -drive file=/dev/null,format=raw \
    >> "$LOG" 2>&1 < /dev/null
rc=$?
set -e
echo "qemu rc=$rc runtime=$(($(date +%s) - start))s" | tee -a "$LOG"
if [ "$rc" != 0 ] && [ "$rc" != 124 ]; then
    echo "QEMU/timeout failed: rc=$rc log=$LOG" >&2
    exit 1
fi
"$HERE/validate-log.sh" "$LOG" "$(grep -n 'guest-console: begin' "$LOG" | head -1 | cut -d: -f1)"
