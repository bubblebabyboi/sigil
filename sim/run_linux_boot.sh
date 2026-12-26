#!/bin/bash
# Boot Linux on the RTL SoC and check the console log: the end marker must
# appear, and neither the kernel nor OpenSBI may have complained before it.
#
# Usage: run_linux_boot.sh <soc_rtl_tb> <dir> <uart.log>
# <dir> holds fw_jump.bin, Image-initramfs and slop.dtb (sw/linux/README.md).
# MAX_CYCLES: default 500 million; a good boot takes about 260 million.
set -uo pipefail
TB=$1 DIR=$2 LOG=$3
BAD='Oops|BUG:|WARNING:|cut here|Call Trace:|Kernel panic|Unable to handle|unhandled signal|rcu.*stall|lockup|blocked for more than|initcall .* returned with|sbi_trap_error'
start=$(date +%s)
# The testbench writes the console to stdout (and LOG), its verdict to stderr.
end=$("$TB" "${MAX_CYCLES:-500000000}" \
  --load 0x80000000="$DIR/fw_jump.bin" \
  --load 0x80200000="$DIR/Image-initramfs" \
  --load 0x83000000="$DIR/slop.dtb" \
  --uart-log "$LOG" --exit-string SLOP_LINUX_BOOT_OK \
  --fail-string "Kernel panic" 2>&1 > /dev/null | tail -1)
rc=$?
wall="$(( $(date +%s) - start )) s"
if grep -a -n -E "$BAD" "$LOG" || [ "$rc" -ne 0 ]; then
  echo "--- end of $LOG"; tail -20 "$LOG"
  echo "LINUX BOOT FAIL: $end, $wall"
  exit 1
fi
echo "LINUX BOOT PASS: $end, no kernel errors or warnings, $wall"
