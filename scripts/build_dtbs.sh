#!/usr/bin/env bash
# Compile the Slopcore device trees (issue #68) from the one source
# sw/linux/dts/slop.dtsi:
#   build/linux/slop-f2.dtb    AWS F2: 48 GiB DDR4 (node 0) + 16 GiB pmem
#                               disk + 16 GiB HBM (node 1), 62.5 MHz timebase
#                               (AFIs with the B1 core clock)
#   build/linux/slop-f2-100.dtb  the same F2 board with the 100 MHz
#                               timebase (AFIs with the B5 core clock, #53)
#   build/linux/slop-qemu.dtb  QEMU virt reference (same map, 10 MHz)
#   build/linux/slop-sim.dtb   Verilator: 128 MiB, embedded initramfs
#   build/linux/slop.dtb       sw/linux/slop.dts = slop-sim (historic name)
# Needs dtc (apt install device-tree-compiler). The blobs carry 4 KiB of
# padding for OpenSBI's in-place fixups.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/linux
for b in f2 f2-100 qemu sim; do  # sw/linux/slop.dts == slop-sim.dts
  dtc -q -I dts -O dtb -p 4096 -o "build/linux/slop-$b.dtb" "sw/linux/dts/slop-$b.dts"
done
dtc -q -I dts -O dtb -p 4096 -o build/linux/slop.dtb sw/linux/slop.dts
cmp -s build/linux/slop.dtb build/linux/slop-sim.dtb
( cd build/linux && sha256sum slop-f2.dtb slop-f2-100.dtb slop-qemu.dtb slop-sim.dtb > dtb.sha256 && cat dtb.sha256 )
