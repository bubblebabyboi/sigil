# 100 MHz FPGA release: build, checks and F2 session (#32, #53, 2026-12-26 UTC)

Source: commit `6d9bb6b` (RTL). OS files: built from the same commit.

## FPGA build

| | |
|---|---|
| Command | `fpga/scripts/build_cl_slop.sh --recipe-b B5 --recipe-hbm H0 --fpga-timing` (Vivado 2025.2, aws-fpga v2.3.5, unencrypted), 52 min 30 s |
| Design timing | WNS +0.133 ns, WHS +0.010 ns, 0 failing endpoints: all constraints met |
| Core clock, 100 MHz | setup +0.133 ns, hold +0.011 ns |
| HBM AXI clock, 250 MHz | setup +0.347 ns, hold +0.017 ns |
| Size | 131,424 LUTs (10.10% of the VU47P), 117,768 registers, 76.5 block RAMs, 32 DSPs for the CL; 82,553 LUTs for the SoC and its host registers |
| DCP | `s3://lattice-hardware-891612553438/slopcore/afi/dcp/2026_12_26-002337.Developer_CL.tar`, sha256 `c5de4485a6fe4920c9a639e15205fdbf15e2c11f7cedeff18110694437541fa1` (downloaded again and checked) |
| AFI | `afi-01de4c95d3a179598` / `agfi-001832f8948ac0d11`, created 01:18:52 UTC, available by 01:41:43 UTC |

## Checks on the same commit, before the hardware

| Check | Result |
|---|---|
| Directed suites (random stalls, no cache, ideal memory), default and FPGA settings | 3,822 of 3,822 runs pass |
| ACT, default and FPGA settings | 2,577 of 2,578 on each; the one failure is `PMPSm_cfg_A_tor_zero-00`, the documented waiver |
| riscv-dv, 90 new programs on both settings | all match Spike, 16,093,201 instructions per setting |
| Linux 6.12 boot in RTL simulation (default settings) | end marker after 260,386,637 cycles, no kernel errors |
| The new Debian image in QEMU | 25 of 25 |

## On the F2 (`f2.6xlarge`, 2026-12-26 UTC)

| Check | Result |
|---|---|
| Hardware tests: memory, firmware, all 8 SDK examples, console, power-off, reboot, 4 GB load and save | 23 of 23 as expected, core clock measured at 100 MHz |
| Memory test of all 64 GiB DDR4 and 16 GiB HBM | 0 errors |
| Debian, started with `slop-linux`, including a reboot | 25 of 25 |
| Second boot from the saved disk | file still there, clean power-off |

| Speed | 62.5 MHz (October) | 100 MHz |
|---|---:|---:|
| Release to login prompt | 5 min 48 s | 3 min 58 s |
| `gcc hello.c && ./a.out` | 22.9 s | 15.5 s |
| `make` of the 6 examples | 6 min 23 s | 4 min 24 s |
| `python3 -c` | 9.9 s | 6.8 s |

A cache line fill takes 54 core cycles from DDR4 and 66 from HBM on
average.
