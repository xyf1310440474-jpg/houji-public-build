#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# validate-log.sh <log> [console-first-line]: guest result and diagnostics.
# Exit zero means integrity PASS.
set -euo pipefail
LOG=$1
[ -f "$LOG" ] || { echo "missing guest log: $LOG" >&2; exit 1; }
FIRST=${2:-1}
console=$(tail -n +"$FIRST" -- "$LOG")
if rg -q 'WARNING:|BUG:|Oops:|bad page|Kernel panic|general protection|Call Trace|KASAN:|pagefault_out_of_memory' <<< "$console"; then
    echo "kernel diagnostic in guest log: $LOG" >&2
    exit 1
fi
if rg -q 'RESULT: PASS' <<< "$console"; then
    echo "guest PASS"
    exit 0
fi
if rg -q 'RESULT:' <<< "$console"; then
    echo "guest did not pass" >&2
    exit 1
fi
echo "no guest RESULT found in log: $LOG" >&2
exit 1
