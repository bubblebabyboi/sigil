# Slopcore Specification (v0.1, Phase 0)

## 1. Goal

A verifiable RV64GCV SoC with hardware acceleration for Solana /
Ethereum / Bitcoin primitives, hardened with OpenROAD, on a credible
path to an MPW shuttle. v1 target is simulation + OpenROAD only.

## 2. ISA contract (target, phased)

RV64GCV = RV64I + Zicsr/Zifencei + M + A + F + D + C + V (RVV 1.0),
privileged spec with M/S/U modes, implemented by the in-house core in
`rtl/core/` (`docs/CORE.md`). The third-party CVA6+Ara stack was the
earlier characterization host; its results are the historical rows of
COMPLIANCE.md. Shipped configuration: RV64IMAFDC + Zba/Zbb/Zbc/Zbs +
Zicond + Zbkb/Zbkc/Zbkx + Zkne/Zknd/Zknh + Zca/Zcb/Zcd, vector as
Zve64d at a fixed VLEN of 512 (element-serial unit). Configuration
statements, not gaps: virtual memory is Sv39 only (`satp` MODE is
WARL Bare/Sv39; Sv48/Sv57 are not implemented), there is no hypervisor
extension (removed in #206), and Zfa is not implemented (so TestFloat `roundToInt` has no
instruction to test). Compliance is only claimed per-extension after
the matrix in COMPLIANCE.md passes. Floating point must pass TestFloat
vectors; vector must pass the RVV arch tests at the fixed VLEN.

## 3. Cryptography

There is no crypto engine: SSH and HTTPS run on the CPU, with its AES,
SHA-2 and carry-less multiply instructions (Zkne/Zknd/Zknh, Zbkb/Zbkx,
Zbc) and 64x64-bit multiplies. The memory-mapped hash and field engine
that sat at `0x2000_0000` was removed on 2026-12-26; Linux never used
it. FPGA images built before that, including `agfi-001832f8948ac0d11`,
still contain it. Section number kept so older references stay valid.

## 4. Memory map (SoC)

Implemented by `rtl/soc/slop_soc_top.sv` (issue #4) and
shared by the RTL SoC, the `soc_tb` C++ platform, and
`sw/linux/slop.dts`:

`0x0000_1000` boot ROM (4 KiB) · `0x0200_0000` CLINT ·
`0x0C00_0000` PLIC · `0x1000_0000` 16550 UART ·
`0x8000_0000` external RAM window.
The SoC instantiates `slop_cpu` (core + L1 I$/D$);
`slop_soc_fabric` routes its memory bus: the RAM window to
the external `mem_req_*`/`mem_rsp_*` memory-bus port
(valid/ready requests, line bursts, any latency; AXI4-mappable,
see `docs/CORE.md`), everything else to the on-chip devices as
single uncached accesses. RAM is external at block level (simulation model, ASIC
SRAM wrapper, or FPGA BRAM/DDR bridge behind the memory bus).

Cacheability (PMA): the L1 caches cache only the configured
windows — by default `0x8000_0000..0xFFFF_FFFF` (DRAM);
everything else (ROM, CLINT, PLIC, UART) is I/O,
accessed uncached as single in-order bus beats so device side
effects happen exactly once.

## 5. Physical targets (v1, non-binding)

Nangate45 @ 100 MHz for the whole SoC in ORFS (done). Sky130 closure
is expected to be area-dominated (RV64GCV ≫ TinyTapeout tile,
tight even in Caravel user area) — hierarchy/macro hardening required.
