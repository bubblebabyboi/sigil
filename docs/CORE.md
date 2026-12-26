# In-house core (issue #18)

Clean-slate SystemVerilog RV64 core replacing the integrated
third-party CVA6+Ara. Target ISA: **RV64GCV** (the configuration the
CVA6+Ara evidence was gathered against), built and verified in stages.
Each stage lands only with its own C++ Verilator testbenches green and
coverage reported; ACT (riscv-arch-test) and Spike tandem runs — which
take far longer — are stage gates, not per-commit checks.

## Verification strategy

- **Per-module C++ Verilator testbenches** (`tb/cpp/`) with C++ golden
  models and randomized stimulus are the fast inner loop. Every new
  module ships with one; `sim/Makefile` builds with
  `--coverage-line --coverage-toggle` and reports merged coverage
  under `build/sim/coverage/`. Line coverage of `rtl/core/` from the
  committed tests is reported in evidence, never asserted by eye.
- **CSR description** ([CSRS.md](CSRS.md)): `csr_desc_tb` compares
  `slop_csr.sv` with `regs/slop_csrs.rdl` for every CSR number, in every
  privilege mode, including guests.
- **Directed self-checking assembly** (`sw/core-tests/`, riscv-tests
  style: nonzero exit = failing test number) runs on the core harness
  for end-to-end ISA semantics per stage.
- **Upstream suites as stage gates**: riscv-tests and ACT4 with a
  Slopcore DUT config (reusing the flow proven on CVA6), Spike tandem
  once the core retires instructions observably.

## Stages

| Stage | Scope | Gate | Status |
|---|---|---|---|
| 1 | RV64I base integer, single-cycle, Harvard SRAM ports | unit TBs (ALU, decoder via directed asm), directed RV64I asm, coverage report | done |
| 2 | M extension + 5-stage pipeline (hazards, forwarding) behind the stage-1 module boundaries | directed M asm (incl. div/rem edges), stage-1 directed suite still green on the pipelined core | done |
| 3 | Privileged M/S/U, CSRs, traps/interrupts, Sv39+Svnapot MMU, PMP | riscv-tests `rv64ui/um` (needs CSR/trap state), ACT I/M + priv suites, Linux boot attempt | Done (riscv-tests 64/64, ACT 180/181 with 1 waiver; OpenSBI/Linux attempt blocked on A — needs stage 4, see evidence log) |
| 4 | A, F/D (IEEE-754, all rounding modes), Zba/Zbb/Zbc/Zbs, Zcb, Zicond, Zkn | ACT suites per extension, TestFloat vectors (flow exists) | **Done**: A + F/D + B/Zicond/Zkn (ACT 494/495). Zcb needs C (stage 5) |
| 5 | C (Zca/Zcb/Zcd) — fetch realignment | ACT C suites, misaligned-fetch probes | **Done**: decompressor + fetch realignment/page-straddle, IALIGN=16 (riscv-tests 123/123, ACT 543/544 with the same 1 waiver) |
| 6 | Linux/OpenSBI boot bring-up — harness CLINT/PLIC/UART/DTB models, OpenSBI + kernel boot (no new CPU extension; S-mode/Sv39 already verified) [#21](https://github.com/bubblebabyboi/slopcore/issues/21) | Boot log to init/shell recorded in `docs/evidence/`; riscv-tests + ACT gates stay green | **Done**: OpenSBI v1.9 + Linux 6.6 to embedded `/init` (`SOC TB PASS`, 508,905,040 cycles); riscv-tests 123/123 and ACT 543/544 stay green |
| 7 | H hypervisor — VS-mode, hypervisor CSRs, two-stage Sv39x4 translation (needed for KVM, **not** for single-level Linux) [#22](https://github.com/bubblebabyboi/slopcore/issues/22) | Own Verilator TBs + directed guest tests; KVM guest smoke (no ACT H suite exists in the pinned tree) | **Done**: 7a CSR/trap skeleton, 7b two-stage translation, 7c HLV/HSV/HLVX/HFENCE, 7d VS interrupts; Linux KVM creates a VM/vCPU and a 4-instruction guest exits via MMIO (`SOC TB PASS`, 502,972,620 cycles); riscv-tests 123/123 and ACT 543/544 stay green |
| 8 | Integer V (RVV 1.0 Zve32x/Zve64x), VLEN 512, ELEN 64 [#23](https://github.com/bubblebabyboi/slopcore/issues/23) | ACT vector suites via `sw/act4-core` (`scripts/build_act4_core.sh`) | **Done** (integer subset): ACT Vx/Vls 1872/1872 self-checking ELFs pass (43 tests not generated/selected, documented in evidence); FP vector (Zve32f/64f/64d) added in stage 9 (#29, Vf32/Vf64 162/162). Reworked element-serial for synthesis/timing (#32, see "Vector unit" below) |

Priority order set 2026-10-14: Linux boot first, then H,
then V. Note on terminology: **V is the Vector (SIMD)
extension; H is the Hypervisor extension.** A normal OS
needs neither — it needs S-mode + Sv39, which stages 3–5
already provide with ACT evidence. The CLINT/PLIC/UART/DTB
+ OpenSBI work is part of stage 6 (the platform Linux boots
on), not a step after it.

Single-cycle in stage 1 was deliberate: ISA semantics (decoder,
ALU, load/store datapath) got verified with zero hazard noise, and
stage 2 reused the same modules inside a classic 5-stage pipeline
— full forwarding to EX (EX/MEM and MEM/WB) plus a WB→ID bypass,
one load-use bubble, all control transfers resolved in EX
(predict not-taken at first; IF predicts them since #57, see
"Branch prediction" below), and exceptions carried to
WB so a trapping instruction and everything younger perform no
writes. The M-unit divider was combinational in stage 2 (a
correctness vehicle); the multi-cycle `slop_muldiv_mc` with
an EX stall has since replaced it (see "M unit" below).
Pipeline performance
beyond correctness is not yet a goal at this stage.

## EX-stage multi-cycle units (fpu-multicycle)

The scalar FPU (`rtl/core/slop_fpu.sv`) is a multi-cycle
unit: the FP instruction stays in EX until the unit completes.
The handshake is generic so other EX units (the multi-cycle M
unit, see "M unit" below) reuse it unchanged:

| Signal | Driver | Meaning |
|---|---|---|
| `req_i` | core | level: the instruction in EX uses this unit and is not already excepting (`idex_valid && uses_unit && !idex_exc && !ex_illegal`) |
| `done_o` | unit | `result_o`/`flags_o` valid this cycle; may be in the issue cycle (fast ops) |
| `ack_i` | core | `ex_advance`: EX moves to EX/MEM this cycle (`!trap_take && !freeze && !mem_stall && !ex_hold`), consuming the result |
| `kill_i` | core | `trap_take`; dropping `req_i` also squashes |

Core side (`slop_core.sv`):

- `ex_mc_busy = OR over units of (req && !done)`; `ex_hold =
  vec_wb_stall || ex_mc_busy`. While `ex_hold`, PC, IF/ID and
  ID/EX keep their contents, a bubble enters EX/MEM, and the
  older instructions in MEM/WB drain normally. `irq_inject` is
  suppressed, so an interrupt is taken on the next instruction
  boundary after the held op completes (precise, never mid-op).
- Held-EX operand refresh: every held cycle copies the
  forwarded `ex_rs1/rs2/frs1-3` back into ID/EX, because the
  producers keep draining through MEM/WB and would otherwise
  fall out of the forwarding window. (This also fixed a latent
  stale-operand bug on the pre-existing `vec_wb_stall` hold:
  `fp_stall_directed.S` test 4 fails on the previous core.)
- Side effects of the EX instruction (fflags accrual, FS dirty)
  commit only in its `done` cycle under the usual
  `!trap_fire && !mem_exc && !mem_stall` gating, so a squashed
  op leaves no architectural trace.
- The unit samples its operands and the resolved rounding mode
  when it accepts the op (idle and `req_i`), so later changes
  of the forwarding network or of `frm` cannot affect it; a
  `done` without `ack` (e.g. `mem_stall` from an older vector
  load) parks the result in a HOLD state until EX advances.
- Adding a unit: compute its `req`, OR `req && !done` into
  `ex_mc_busy`, drive `ack_i` from `ex_advance` and `kill_i`
  from `trap_take`, select its result into `ex_result`, and
  gate any EX-committed side effect with its `done`.

FPU structure: every operation is a chain of stage functions in
`slop_fpu_ops.svh` (unpack, special cases, align, add,
normalise, round; radix-2 restoring divide/sqrt steps; float/int
conversions). `slop_fpu` puts a register after each stage
and runs `FPU_DS_BITS` (= 2) divide/sqrt steps per cycle. The
vector unit runs its FP elements on the same FPU instance (see
the vector unit below). `fp_eval` chains the very same
functions combinationally; it is the simulation reference:
every FPU completion, scalar or vector, is asserted against it.
Normalisation uses log-depth leading-zero shifters; there are no
data-dependent loops.

Latency (cycles the instruction occupies EX; 1 = no stall):

| Operation | Cycles |
|---|---|
| `fsgnj*`, `fmv.x.*`, `fmv.*.x` | 1 |
| `feq/flt/fle`, `fmin/fmax`, `fclass`, any special-operand shortcut (NaN/Inf, 0×Inf, x/0, 0/x, √±0, √−x) | 2 |
| `fcvt.int.fp`, `fcvt.fp.int`, `fcvt.s.d`/`fcvt.d.s` | 3 |
| `fadd`/`fsub`/`fmul` (S and D) | 5 |
| `fmadd`/`fmsub`/`fnmsub`/`fnmadd` | 7 |
| `fdiv.s`/`fsqrt.s` | 17 |
| `fdiv.d`/`fsqrt.d` | 32 |

## Requirements carried from the CVA6+Ara characterization

These are measured third-party deviations the in-house core must not
repeat; each needs a directed test before the corresponding stage is
called done:

1. `vfirst.m`/`vpopc.m` examine only active elements (index < `vl`),
   and mask-result tails follow `vma` (`mu` = undisturbed). Ara
   violates both at small `vl`
   (`docs/evidence/act-vector-vfirst-probe-2026-10-13.log`).
2. LR/SC and AMO fault causes use the load-side cause class the
   privileged spec requires; CVA6 reports store-side causes for LR
   (waived in the merged evidence, issue #20). Met: the in-house
   core takes LR faults through the load path (causes 4/5/13), as
   Sail does; ACT Zalrsc/ExceptionsSvZalrsc* pass on the core.
3. PMP `pmpcfg` readback does not silently set bits the software
   cleared (CVA6 G=1 readback waiver, issue #20). Met: the in-house
   core has PMP grain G=0 and `pmpaddr` reads back the stored
   `[53:0]` verbatim (`rtl/core/slop_csr.sv`).
4. Misaligned scalar accesses: decide trap-vs-emulate before stage 3
   and test the declared behavior (stage 1 traps; Zicclsm is not
   claimed).

## Memory interface and L1 caches

The stage-1..9 core read memory combinationally (same-cycle
`imem_rdata_i`/`dmem_rdata_i`). That contract is retired: the
core now has two latency-tolerant request/response ports, and
`rtl/core/slop_cpu.sv` wraps it with a blocking L1 I$, a
blocking write-back L1 D$ and a two-master bus arbiter behind
one memory-bus master port. Synchronous SRAM/BRAM and DDR can
now sit behind the caches (#32 F2 gap 2, #11, #4).

```text
 slop_cpu
 +-------------------------------------------------------------------------+
 | slop_core                                                               |
 |   IF --ireq/irsp--> slop_icache -------+                                |
 |   MEM/PTW --dreq/drsp--> slop_dcache --+-> slop_bus_arb --> mbus master |
 |   FENCE.I --icache_inval--> I$                                          |
 +-------------------------------------------------------------------------+
```

### Core ports (core <-> L1)

Instruction port: `ireq_valid_o`, `ireq_ready_i`, `ireq_addr_o`
(PA of an aligned 32-bit word), `irsp_valid_i`,
`irsp_rdata_i[63:0]` (the aligned doubleword around it),
`irsp_wide_i` (both words are valid; an uncached fetch returns
only the requested one), plus `icache_inval_o` (FENCE.I pulse).
Data port: `dreq_valid_o`, `dreq_ready_i`, `dreq_addr_o` (exact
byte PA), `dreq_op_o` (`DOP_LOAD`/`DOP_STORE`/`DOP_CLEAN`,
`slop_cache_pkg`), `dreq_wdata_o` (lane-replicated store
data), `dreq_be_o` (accessed lanes, for loads too),
`drsp_valid_i`, `drsp_rdata_i` (the aligned 64-bit word). Two
qualifiers go with a request: `dreq_may_o` (one may be presented this
cycle; from registered state, before its permission checks) and
`dreq_fast_o` (it may be answered in this cycle: MEM's requests, never
the walker's). The look-ahead `dpre_valid_o`, `dpre_load_o`,
`dpre_addr_o[11:0]` names the access MEM is expected to make in the
next cycle.

Rules: at most one request in flight per port; a request is
accepted in the cycle `valid && ready`; every accepted request
gets exactly one response, no earlier than the next cycle, except that
the D$ answers a look-ahead hit in the accept cycle. The core may change or withdraw a request that has not been
accepted (e.g. a fetch whose PC was just redirected), so an L1
must decide acceptance in the cycle itself (the caches accept
whenever idle; the I$ also in the cycle of a hit).

Pipeline behaviour:

- **IF** holds `pc_q` until its fetch word is in the fetch buffer
  (`fetch_stall`). The buffer (`fb_q`) has two doubleword slots:
  the one `pc_q` is in and the next one. While IF has its word or
  is waiting for it, the next doubleword is prefetched if it is in the
  same page, the current one came from cacheable memory, and the PMP
  allows the whole page. The I$ accepts a request in the cycle it
  answers the previous one with a hit, so sequential code gets 8 bytes
  per cycle (#58). The page's PMP verdict is kept (`pgv_*`) until fetch
  leaves the page or the target buffer is emptied; code in a page that
  the PMP splits is fetched word by word. The buffer only supplies data: every word IF
  consumes is translated and PMP-checked in that cycle, so faults
  do not depend on what was prefetched. A 32-bit instruction that
  crosses a word boundary takes one cycle when both halves are
  buffered and allowed, else two. A flush or trap, and a CSR
  write to `satp`, `vsatp`, `hgatp` or the PMP, empties the
  buffer and marks an outstanding fetch stale (`ifq_drop_q`).
- **Branch prediction** (#57). When IF hands an instruction to ID, it
  also picks the next `pc_q`:
  - a conditional branch follows its two-bit counter (64 counters,
    indexed by `pc[6:1]`), a `jal` is always taken; the target comes
    from the instruction itself;
  - a return (`jalr` from `x1`/`x5` that does not link) goes to the top
    of a 4-entry return stack, which calls push. The stack pointer is
    restored from its EX copy on a flush;
  - other indirect jumps are not predicted.

  The fetch after a predicted jump has no empty cycle if the target
  buffer (#138) holds the target: 16 entries, direct-mapped by
  `pc[6:3]`, each with the doubleword at a recent target and its whole
  virtual address as tag. A hit fills buffer slot 0 in the target's
  first cycle, while the I$ fetches the doubleword after it. Only
  cacheable doublewords in pages that the PMP allows as a whole are stored. The
  word consumed is still translated and PMP-checked, and a trap, any
  flush not caused by a jump or branch (xRET, `sfence`, `hfence`,
  `fence.i`), I$ invalidation, or a CSR write to `satp`, `vsatp`,
  `hgatp` or the PMP empties the target buffer
  (`target_buffer_directed.S`).

  EX compares the guess with the outcome (`ex_mispredict`) and flushes
  IF/ID and ID/EX if it was wrong, the same two slots as before. The
  counters and the stack are hints only and need no invalidation.
- **Second lane** (#58). Up to two instructions issue per cycle. IF hands
  over a second instruction when its bytes are buffered, it lies in the
  same, wholly allowed page, and the first one is neither a jump nor
  predicted taken; it is predicted like the first. IF/ID is a queue of
  two (`ifid_*`, then `ifid1_*`), so an instruction left behind can pair
  with the next one fetched.

  Lane 0 is the full pipeline. Lane 1 (`idex1_*`, `exmem1_*`,
  `memwb1_*`) has one ALU and takes only `OP`, `OP-IMM`, `LUI` and
  `AUIPC` instructions that the ALU executes. It cannot trap, redirect
  or stall, so every exception, memory access, CSR access and redirect
  is still in lane 0. ID issues a pair (`pair`) when:
  - one of the two is such an ALU instruction and the other is an ALU,
    B-extension, multiply, scalar load/store, branch or jump
    instruction;
  - the younger neither reads nor writes the older one's destination,
    and does not wait for a load, a multiply or a crypto result;
  - no interrupt is pending.

  Everything else (CSR, system, fence, atomic, divide, FP arithmetic,
  vector) issues alone. If the older of a pair is the ALU instruction it
  takes lane 1 and the younger one lane 0 (`id_swap`; `idex1_old_q`
  keeps the order). When lane 0 redirects or traps, a younger lane 1
  instruction is dropped and an older one completes and counts. Both
  lanes forward to both, and the register file has four read and two
  write ports (on the FPGA two LUT RAM copies and a last-writer bit per
  register). `minstret` counts up to two per cycle; the commit trace
  writes a pair as two lines with the same cycle, in program order.
  `+define+SLOP_SINGLE_ISSUE` builds the core without lane 1
  (`make -C sim core-single`). Tests: `pair_directed.S`.
- **Event counters** (#161). `mhpmcounter3-10` count one of 24 events
  each, chosen by `mhpmevent3-10`; `hpmcounter3-10` are the user copies.
  The events are registered where they happen (`ev[]` in `slop_core.sv`,
  misses in the caches), so nothing in the pipeline waits for them and a
  count is a few cycles old when read. In simulation `slop_perf.svh`
  compares every pulse with its own, separately derived counters. No
  overflow interrupt (Sscofpmf).
- **Block timer** (#115). Two read-only custom CSRs: `0xCC0` counts clock
  cycles since reset, `0xCC1` counts traps taken (interrupts in bits
  31:0, exceptions in 63:32). Neither can be written or stopped, and the
  TM bits of `mcounteren`/`hcounteren`/`scounteren` gate them like
  `time`. A read returns the cycle in which it leaves EX. It issues
  alone, and a busy unit or a pending memory access of an older
  instruction holds it in EX, so two reads differ by exactly the cycles
  the code between them took plus one. `time` is no longer a counter of
  the core: it is the CLINT's `mtime`, one cycle late (input `time_i`).
  C interface: `slop_time.h` ([PROGRAMMING.md](PROGRAMMING.md#13-performance-counters)).
  Tests: `block_timer_directed.S`, `sw/examples/block_timer`.
- **PMP verdicts from a table** (#151, `FPGA_TIMING` only; `slop_pmp`).
  Fetch, data accesses and the page-table walker each have a small table
  of verdicts: four blocks of 4 KiB or 2 MiB that one PMP entry covers
  as a whole (or none touches), and one exact verdict for an access
  inside a block that the PMP splits. A verdict that is not there is
  worked out from registers, by a checker the three share, in 3 cycles;
  the core waits as for a translation. A write to a PMP register empties
  the tables. Every verdict is compared with the direct check in
  simulation, and with a model of the specification in `csr_tb`.
- **Uncached fetches are never speculative** (#131). `ireq_spec_o`
  is high while any older instruction is in the pipeline, and the I$
  does not accept an uncached fetch until it is low. So a wrong path,
  or the instructions behind one that will trap, cannot reach a device
  mapped as executable. Cached fetches ignore it.
- **MEM** issues its access only when no older instruction is
  trapping (`!trap_fire`), so a MEM access is never abandoned;
  the whole pipeline holds (`mem_stall`) until the final
  response. A D$ hit normally responds in the access's first MEM
  cycle, so it does not hold the pipeline at all. Stores, SC and AMO write phases are therefore
  non-speculative when they reach the D$. A failing SC makes
  no access. AMOs are a LOAD then a STORE of the combined
  value, with the port held by MEM in between (single hart:
  atomic). LR/SC reservations stay physical-address based in
  the core and survive D$ evictions.
- **Look-ahead** (#110). EX sends the page offset of its load or store
  to the D$ (`dpre_*`), which reads its arrays while the instruction
  moves to MEM. Translation, PMP and the tag compare then share the
  first MEM cycle. While MEM keeps the pipeline for itself the
  look-ahead names MEM's own next access: the vector access about to
  be made (two cycles per access on a hit) or an AMO's write
  phase. It is only a hint: a wrong, lost or repeated one costs a
  cycle and changes no result, so flushes and traps ignore it.
- **Page-table walker** requests share the data port and go
  through the D$ (coherent with PTE stores by construction;
  A/D updates are D$ stores). MEM has priority; an MMU
  flush/abort (SFENCE.VMA, trap) while a walker request is out
  drops its response, and so does a walk the MMU abandons
  itself (`walk_abandon_o`: a data-TLB miss preempting a fetch
  walk, a G-stage GPA-width fault), including a read issued in
  the abandoning cycle (issue #73; `ptw_preempt*_directed.S`,
  `ptw_gwidth*_directed.S`). The A/D update is atomic: from
  the read of a leaf PTE that needs A/D to its write-back the
  walker keeps the port (`walk_lock_o`; for a VS leaf under
  two-stage translation this spans the G-stage walk of the
  PTE's GPA), so an older store to that PTE cannot land in
  between and be overwritten by the stale PTE with A set
  (`ptw_ad_store_race_directed.S`, `ptw_svadu_race*_directed.S`).
  PMP-denied PTE accesses complete without a memory access.
  Simulation checks: the walker takes only its own response
  (`a_walk_rsp`), and a live walker request always belongs to
  the walk in progress (`a_walk_live`).
- **FENCE.I** (MISC-MEM funct3=001) serializes in EX like
  SFENCE (redirect to pc+4, younger instructions flushed), then
  in MEM issues `DOP_CLEAN` (D$ writes back every dirty line)
  and, on its response, pulses `icache_inval_o`. Fetch is
  blocked while FENCE.I is in MEM. A refill in flight when the
  I$ is invalidated does not leave its line valid.
- **SFENCE.VMA** needs nothing from the caches: both are
  physically indexed and tagged, so TLB invalidation is the
  whole job (as before).
- Misaligned accesses still trap in EX and never reach a port.
  Vector loads/stores issue one access per response.
- The vector load/store sequencer in MEM issues one D$
  request per element group (see "Packing" below) or per active
  element (or segment field) and completes it only on its response
  (`vls_elem_done` waits for `mem_port_done`); MEM is frozen while
  it waits. Vector accesses to I/O addresses go out as single
  uncached beats per element, like scalar ones.
- Front-end holds: IF consumes its word only when ID can
  accept it (`!stall && !ex_hold` and no MEM stall), so a word
  that arrives while EX is held stays buffered. `ex_hold` is
  the generic EX hold (vector unit and every multi-cycle EX
  unit: FPU, M unit), so a new unit on that handshake is
  covered automatically.

### Caches

| | I$ | D$ |
|---|---|---|
| Default geometry | 64 sets x 2 ways x 64 B = 8 KiB | 64 sets x 4 ways x 64 B = 16 KiB |
| sky130hd SoC config | 64 sets x 1 way x 64 B = 4 KiB | 64 sets x 1 way x 64 B = 4 KiB |
| Policy | read-only, blocking | write-back + write-allocate, blocking |
| Replacement | first invalid way, else round-robin | same |
| Arrays (per way) | data 512 x 64 b, tag 64 x 44 b | data 512 x 64 b (8 byte lanes), tag 64 x 44 b |
| Flops | valid bits | valid + dirty bits, 1-line write-back buffer |

Parameters on `slop_cpu`: `IC_SETS`, `IC_WAYS`, `DC_SETS`,
`DC_WAYS`, `LINE_BYTES` (power of two, 16..2048), and the
cacheable windows below. `slop_soc_top` passes its own
`IC_SETS/IC_WAYS/DC_SETS/DC_WAYS` (same defaults) through; the
sky130hd flow and the sky130 simulation builds set
`IC_WAYS=1 DC_WAYS=1` (`SLOP_SOC_PARAMS_SKY130` in
`rtl/slop_soc_files.mk`; see `docs/SOC_AREA.md`). Arrays are
`slop_sram_sp` instances: single-port, synchronous read, per-lane
write mask, no read-during-write forwarding needed — i.e. an SRAM
macro or a BRAM in NO_CHANGE mode. Read latency is one cycle, or two
with registered SRAM outputs (`slop_cache_pkg::SRAM_OREG`: always
on for the sky130 macro build, `+define+SLOP_SRAM_OREG` elsewhere;
off by default). Hit latency is one cycle after acceptance (two with
`SRAM_OREG`: an `S_RD` wait state before the lookup), or the accept
cycle itself for a D$ look-ahead hit; a miss adds a
line refill (one burst) plus, for a dirty victim, a line
write-back (one burst) before it, then a one-cycle replay.
Uncached responses are registered in the cache (one extra
cycle), so no bus input reaches the core combinationally: the
core sees only cache state and SRAM outputs.

Write-back was chosen over write-through because every store
would otherwise be a bus transaction (and, with blocking
caches, a pipeline stall of a full DDR round trip on F2); the
costs are a dirty-victim buffer and a clean-all walk on
FENCE.I: it visits every line (SETS x WAYS = 256 cycles at
least for the default D$) and adds a line write-back burst per
dirty line; Linux issues FENCE.I when it maps new executable
pages.

### D$ look-ahead and store buffer

- The look-ahead needs the set index inside the 4 KiB page offset
  (`DC_SETS * LINE_BYTES <= 4096`, true for every shipped geometry) and
  a one-cycle array read. Otherwise, and with `SRAM_OREG`, the D$ keeps
  the two-cycle path for every access and has no store buffer.
- The D$ remembers the set and doubleword it read ahead (`e_da_q`) and
  compares them with the request, so it never relies on the core's
  pipeline to know whether the look-ahead was for this access.
- The arrays have one port. A store hit therefore marks its line dirty
  and parks its byte lanes in a one-entry buffer, which is written into
  the array in the first cycle without a look-ahead load. If the buffer
  is full and another store arrives, the buffer is written at once and
  a load behind that store loses its look-ahead (one cycle).
- Every lookup, including the page-table walker's, takes the buffered
  lanes in place of the array's, so the buffer is not visible outside
  the D$. It is empty before a victim line is read, a line is filled or
  FENCE.I writes a line back.
- Still two cycles: walker accesses, an access that waited for its
  translation, and an AMO/SC or load whose look-ahead lost the port.

Tests: `dcache_tb` (right, wrong, stale and missing look-ahead) and
`store_buffer_directed.S` (every store size and offset against every
load in the doubleword, evictions with the buffer full, AMO, LR/SC and
FENCE.I straight after a store).

### Cacheability (PMA)

A PA is cacheable iff `cache_en_i` (a strap; 0 makes every
access uncached) and it lies in `[C0_BASE, C0_BASE+C0_SIZE)` or
`[C1_BASE, C1_BASE+C1_SIZE)` (size 0 disables a window).
Defaults: C0 = DRAM `0x8000_0000..0xFFFF_FFFF`, C1 off, so the
`soc_tb`/DT boot ROM (`0x1000`), CLINT, PLIC and UART are I/O.
`core_tb` adds C1 = `[0, 0x1000_0000)` for the directed tests
at PA 0, leaving the exit address `0x1000_0000` and the test
device at `0x2000_0000` uncached. Uncached accesses are single
bus beats with the exact byte address and lanes, issued once,
in program order (device side effects happen exactly once);
uncached instruction fetches are also single beats.

### Memory bus (mbus)

One master port; one transaction on the bus at a time.
Request channel (valid/ready; the master never withdraws a
presented beat): `req_addr`, `req_write`, `req_len` (beats-1),
`req_wdata`, `req_be`, `req_last`, `req_inst` (instruction
fetch, like AXI `ARPROT[2]`). A read is one request beat
answered by `len+1` response beats; a write is `len+1` request
beats (each with its own address) answered by one response
beat. Response channel: `rsp_valid` (no ready — the master is
always waiting), `rsp_rdata`, `rsp_last`. Line transfers are
`LINE_BYTES/8` incrementing 64-bit beats from the line base.
This maps 1:1 onto AXI4 (AR/R; AW+W/B with RREADY=BREADY=1) or
directly onto a BRAM controller; there is no error response
yet (no bus-fault pin on the core, as before).

### SoC integration

`rtl/soc/slop_soc_top.sv` instantiates `slop_cpu`.
`slop_soc_fabric` sends RAM-window requests (PA >=
`0x8000_0000`, the only cacheable window) unchanged to the
SoC's external memory-bus port and turns every other request
into one device access: the access is presented to the
selected device (boot ROM, CLINT, PLIC, UART)
for one cycle, with the read-enable/byte-enables asserted exactly once, and
the captured data is returned as a single response beat one
cycle later. Boot-ROM instruction fetches use the same path
without a read-enable. The core's former `dmem_stall_i` input
is gone; the request/response data port covers it. `rst_ni` reaches the SoC through a two-flop
reset synchronizer in `slop_soc_top` (asynchronous assert,
release two rising edges after `rst_ni` rises). For FPGA builds
`rtl/fpga/slop_fpga_top.sv` wraps the SoC and serves the external
memory bus from an AXI4 master (`slop_mbus_axi4`: single beats as
narrow 8-byte transfers, line bursts as INCR bursts of 64- to 512-bit
beats); see `docs/FPGA_F2.md` (F1).

### Performance expectations

Both caches are blocking. An I$ hit costs two cycles (request,
response; three with `SRAM_OREG`, i.e. on sky130). A fetch returns 64
bits, so straight-line 32-bit code can run at one instruction per cycle
(two per three cycles on sky130). A load or store that hits the D$ does
not hold the pipeline (two or three cycles in MEM on sky130); a load
still costs one bubble if the next instruction uses its result. Misses
add the bus latency plus an 8-beat burst (and a write-back burst for
dirty victims). Obvious next steps: critical-word-first refills and
more than one outstanding miss. Recorded cycle counts are in `docs/evidence/`.

### Test harness

`core_tb` and `soc_tb` instantiate `slop_cpu` and model the
bus slave (`tb/cpp/mbus_model.h`) with seeded random latency,
inter-beat gaps and request backpressure (`--mem-lat A:B`,
`--mem-gap N`, `--mem-ready PCT`, `--mem-seed S`) and can turn
the caches off (`--no-cache`). `core_tb` observes stores at the
core's data port (`dbg_st_*`) for the exit/HTIF protocol,
because `tohost` is cacheable and may never be written back.
`make core-test` runs every directed test with caches on and
random latency, and again uncached.

Unchanged from stage 1: the reset PC is `boot_pc_i` (`0` for
the directed binaries, the ELF entry in HTIF mode); `trap_o`
pulses with `trap_cause_o`/`trap_pc_o` when a trap is taken,
and `trap_halt_i` freezes on the first trap for the
`--expect-trap` tests. Directed tests run from PA 0 and end
with a store to `0x1000_0000` (0 = pass, nonzero = failing
test number).

## Bit manipulation and crypto: `slop_bext` and `slop_crypto_pipe`

`rtl/core/slop_bext.sv` does the short bit-manipulation instructions in
EX, next to the ALU. The others are in `rtl/core/slop_crypto_pipe.sv`
(#207), which works like the multiplier below: it samples the operands
as the instruction leaves EX and moves with the pipeline registers. A
new instruction can start every cycle, and none takes longer for some
operands than for others.

| instructions | result ready | instructions that read it wait |
|---|---|---|
| `sha256*`, `sha512*`, `xperm4/8`, `clmul*`, `clz*`, `ctz*`, `cpop*` | end of MEM, like MUL | 1 cycle |
| `aes64*` (`slop_aes`) | WB, like MULH | 2 cycles |

- **Waiting.** `cry_stall` is the wait in ID. No instruction in EX reads
  a result that is still in the unit (`a_mul_fwd`, `a_lane1_mul`).
- **Changing a stage.** `bop_pipe` and `bop_wb` in `slop_bext_pkg.sv` say
  which instructions the unit does and which of them are ready in WB. The
  core follows them.
- **SHA** is eight separate XORs, 435 LUTs in Yosys. Sharing the
  rotations between the instructions (#210) was tried in three forms:
  407, 445 and 691 LUTs. The best one saves 28 LUTs, needs one more
  level, and is larger once the FPGA's wide multiplexers are used.
- **Unused parts keep still.** The registers of AES, `clmul`, `xperm` and
  the rest are only written for an instruction of their own.
- **Tests:** `crypto_pipe_tb.cpp` (results and latency, against a golden
  model), `crypto_pipe_directed.S`, `crypto_irq_directed.S`.

## M unit: `slop_mul_pipe` and `slop_muldiv_mc`

Multiplies (#135) do not hold EX. `rtl/core/slop_mul_pipe.sv` samples
the operands as the multiply leaves EX and moves with the pipeline
registers, so a new multiply can start every cycle and traps and
squashes need no handling of their own:

| op | result ready | instructions that read it wait |
|---|---|---|
| MUL, MULW | end of MEM, like a load | 1 cycle |
| MULH, MULHSU, MULHU | WB (`wb_result`) | 2 cycles, in ID; WB-to-ID bypass |

`mul_stall` is that wait. A high half is never forwarded to EX
(`a_mul_fwd`). The multiplier is 65×65 signed (per-op sign/zero
extension) as four 33×33 signed partial products: 2×2 DSP48 tiles on
FPGA, Booth arrays on ASIC. With `+define+SLOP_MULDIV_COMB` multiplies
stay in the single-cycle unit. The rest of this section is the divider.

`rtl/core/slop_muldiv_mc.sv` is the divider in EX
(`u_muldiv`), on the generic multi-cycle handshake above:
`muldiv_req = idex_valid && muldiv && !idex_mul && !idex_exc && !ex_illegal`,
its `req && !done` term is ORed into `ex_mc_busy`, `ack =
ex_advance`, `kill = trap_take`. Operands are sampled in the
issue cycle, so later forwarding changes are ignored;
`done_o`/`result_o` come only from unit registers. The unit
returns to IDLE on ack, kill or a dropped `req`, and nothing is
registered in a done state, so a done result can never be seen
by the next op (which always starts from IDLE). The M unit and
the FPU are asserted (simulation) never to be in flight together,
and an M op never shares EX with an FP or vector op. Vector
integer mul/div (in `slop_vec`) are unaffected. An interrupt
waits for a held M op like any EX hold
(it is injected on a younger instruction). An older instruction's
exception kills it (`kill = trap_take`) and it re-executes after
the handler returns. That kill can come at any cycle of the op: an
older access parked in MEM by `mem_stall` (a page-table walk, or a
vector load/store that faults on a later element) keeps the M op
running in EX for as long as the stall lasts. A result finished
during the stall is acked in the cycle the stall ends with the
fault and then flushed from EX/MEM by the trap; a trap firing in
the done cycle itself kills the unit in its done state. Covered by
`md_kill_directed.S` (vector load faulting on element 8 behind
long divides, multiplies and x/0; x/0 behind a misaligned load)
and `md_irq_directed.S`.

| op | cycles in EX, default `COMB=0` (minimum 2: every divide stalls EX) |
|----|------------------------------------------------------------------|
| DIV/REM(U)(W) by zero, signed overflow | 2 |
| other DIV/REM(U)(W) | 3 + n, n = max(0, ceil((clz\|b\| − clz\|a\| + 1)/2)) |

n is 0..32 (0..16 for W forms): |a| < |b| with a different MSB
position takes 3 cycles, a full 64-bit quotient 35 (the unit's
`done` is in cycle 1 / 2 + n counting the issue cycle as 0). The core
builds the unit with `MUL=0`; its own three-cycle multiplier remains for
the unit test. Divider: radix-4 restoring recurrence on
magnitudes (compare against d, 2d, 3d in parallel), normalized by
leading-zero counts so only significant quotient digits iterate;
FIX applies signs and the W sign extension. `COMB=1` keeps the legacy
single-cycle behaviour behind the same handshake (`done_o = req_i`);
the core selects it with `+define+SLOP_MULDIV_COMB`
(`make -C sim core-mdcomb` runs the directed suite on that build).
Simulation builds cross-check every completion against
`slop_muldiv`.

Verification (`make -C sim muldiv_mc`, `tb/cpp/muldiv_mc_tb.cpp`,
golden `tb/cpp/muldiv_golden.h`): edge-operand cross product and
exhaustive −20..20 operands for every op and W form, every divider
step count, and 1M randomized ops with handshake stress (done held
without ack, operands scrambled while busy, ack noise, back-to-back
issue, kill / req drop / asynchronous reset at every cycle of an
operation including the done hold); exact latency is checked on
every op. Verilator line and toggle coverage of
`slop_muldiv_mc.sv` is 100% (COMB=0 and COMB=1 builds merged).

Block synthesis (`scripts/synth_unit_nangate45.sh`, Yosys `synth
-booth` + ABC, OpenSTA at 10 ns, no placement/buffering; evidence in
`docs/evidence/muldiv-multicycle-upstream-2026-10-16.log`):

| unit | cell area | flops | worst path |
|------|-----------|-------|------------|
| `slop_muldiv` (combinational) | 49,787 µm² | 0 | 115.8 ns in→out (1,758 cells) |
| `slop_muldiv_mc` | 28,566 µm² | 274 | 4.69 ns reg→reg (MUL1 partial products, 70 cells); 4.25 ns reg→`result_o` (MUL2 sum); divider ITER step 3.3 ns |

Reset PC is the `boot_pc_i` input (`0x0000_0000` for the directed
binaries, the ELF entry point in HTIF mode). Traps assert `trap_o` with
`trap_cause_o` (RISC-V mcause encoding) and freeze the PC; full trap
handling state arrives in stage 3. The core harness
(`tb/cpp/core_tb.cpp`) maps RAM at 0 and treats a store to
`0x1000_0000` as test exit (value 0 = pass, nonzero = failing test
number), matching the `sw/core-tests/` convention.

## Vector unit (element-serial, #32)

The original vector unit evaluated whole register groups
combinationally (up to 64 elements, each with its own adder,
multiplier, divider and `fp_eval`, over 4096-bit group ports
from a 32x512 flop VRF). It is now element-serial over a
64-bit datapath, so its logic does not grow with VLEN and it
can close timing.

**VRF read latency.** One cycle by default; two with
`slop_cache_pkg::SRAM_OREG` (sky130), where each read port has an
output register after its replica, loaded under the consumer's
`ld_*` enable. The vector unit then inserts a stage **R** between S0
and S1 (the slot whose reads are in flight; R and S1 stall together,
the output registers load only when S1 takes R's slot), a
`vrgather.vv` vs2 read waits one extra S1 cycle, and the MEM
sequencer spends a `VLS_RW` cycle between an element's VRF read and
its access. Element results and the write-combining rules are
unchanged (the old-vd currency flag is also cleared by writes while
the slot is in R).

**VRF** (`slop_vregfile.sv`): 32 x 512 bits stored as 256
64-bit words (`{reg, word}` addressing). Three identical 1R1W
256x64 RAM replicas with byte-write enables and *synchronous*
read (address sampled when `re` is high, output held while
low), one per read port: A (vs2 / index), B (vs1), C (old vd
/ store data); every write goes to all three. Each replica
maps to one SDP BRAM (or LUTRAM) on FPGA or a 1R1W
byte-masked SRAM macro on ASIC. A replica never sees a read
of the word written in the same cycle (SRAM macros leave it
undefined): a read that collides with a full-word write is
served from the write data (one-cycle write-first bypass), and
a read that would collide with a partial write is illegal
(asserted in simulation). The vector unit's S3 write combining
makes almost every element write full-word, and S0/gather
retry a read that would hit a partial write one cycle later
(see docs/SOC_AREA.md). v0 is mirrored in a 512-bit shadow register so any
element's mask bit is available without a read port. The
port mux gives the MEM vector load/store sequencer the ports
while a vector memory op is in MEM, the vector unit
otherwise (they never overlap).

**Vector unit pipeline** (`slop_vec.sv`), one element
per cycle in steady state:

| Stage | Work |
|---|---|
| S0 | slot sequencer over `[vstart, vl)` (plus a seed and a final-write slot for reductions, one word per slot for `vmv<nr>r`); issues the three word reads, samples `v0[i]`; slide/gather-by-scalar source indices are computed here |
| S1 | extracts each operand element from its word (byte shift + width mask); `vrgather.vv`/`vrgatherei16` spend a second S1 cycle turning the vs1 element into a vs2 read |
| S2 | single-cycle integer ALU, compares/mask bits, fixed-point rounding (`vxrm`) and saturation (`vxsat`), reduction/iota/compress/cpop/first accumulators; or a multi-cycle sub-unit (below); mask-destination ops accumulate 64 bits in a word register seeded from the old vd word |
| S3 | write-back register: places the element in its word with byte enables (or writes a whole word) |

Multi-cycle elements hold S2 and back-pressure S1/S0:
radix-2 restoring divider (prep, SEW iterations, sign/special
cases), and FP elements as one or more FP sub-steps
(widening forms: convert vs2, convert vs1, operate;
`vfwred*`: convert, fold). Each sub-step is one operation on
the core's scalar `slop_fpu` (the vector unit drives its
ports while busy: no scalar FP op can be in EX then, so
sharing costs a 2:1 operand mux instead of a second FPU), or
for `vfrec7`/`vfrsqrt7` a two-cycle estimate in the vector
unit (`unpack`, register, `fp_est_fin`). Every sub-step result
is registered before use, so the FP datapath never chains
into the vector write-back. A sub-step takes the scalar
latency of that operation plus one cycle (e.g. `vfdiv.vv`/`vfsqrt.v` 18 (e32) /
33 (e64), `vfwmacc` 16, estimates 3); inactive (masked-off)
elements skip the FPU. Simulation asserts each sub-step result
against `fp_eval`/`fp_estimate` on the issued operands.

Streaming (#112): `vfadd`, `vfsub`, `vfrsub`, `vfmul` and the
single-width `vfmacc` family do not hold S2. All elements of an
instruction run the same operation, so they follow each other
through the FPU's stage registers, one per cycle (`fpu_strm_o`),
and come out in order after the scalar latency (`fpu_sdone_i`).
A small queue (`sf_q`) keeps their write addresses, and `done`
waits until it is empty. Integer multiplies (all widths,
widening, MAC, `vsmul`) stream the same way through the core's
`slop_mul_pipe`: MEM and WB have drained by then, so its stages are
free; their addend waits in `sa_q`. Compares, min/max, conversions, divide,
square root, widening forms and reductions still take sub-steps.

Read-ahead safety: S0 reads up to three elements ahead of
the write in S3 (four with the `SRAM_OREG` stage R). For every source/destination overlap RVV
allows (identical groups, widening into the high half,
narrowing or mask results into the low part) destination
element j only overwrites source elements <= j, which have
already been read, so in-order processing is exact; the
randomized TB exercises each allowed overlap. Prestart,
tail and masked-off elements are never written (agnostic =
undisturbed).

**Core integration** (`slop_core.sv`): a vector
arithmetic op holds EX (IF/ID frozen, bubbles into EX/MEM)
from the cycle it reaches EX until `done`. It *starts* only
when no older instruction can still trap (`!trap_fire`,
`!mem_exc`, `!mem_stall`) and no vector load/store is in
MEM, so its element writes are precise; its CSR side effects
(`vxsat`, `fflags`, VS/FS dirty, `vstart := 0`) commit in the
cycle it leaves EX. Interrupts are injected in ID and so are
taken at the instruction boundary after the op (latency
bound = the op's cycle count, at most 5,124 cycles for
`vdiv` e8 m8 vl=512). The MEM sequencer steps one element group,
element or segment field at a time through the MMU/PMP/data port: RD cycle (VRF
reads for index and store data), ACC cycle (held across TLB
misses), load elements written to the VRF as they complete
(gated by `!trap_fire`); segment loads buffer one element's
fields and write them after the last field, so a fault never
leaves a partial segment. A fault sets `vstart` to the
element index (earlier elements committed); fault-only-first
trims `vl` for a fault on any element other than element 0
(only an element-0 fault traps). Whole-register loads/stores
and `vmv<nr>r.v` honor `vstart` (in elements of the encoded
EEW, resp. SEW). A CSR access or vset in EX is held for as
long as a vector load/store is in MEM (the pipeline is
frozen by `mem_stall` for all but its last cycle anyway), so
it observes that instruction's `vstart`/`vl` updates.

Packing (#111): in a consecutive access (unit-stride, whole-register,
mask and fault-only-first, no segments) all elements that share a
64-bit memory word and a 64-bit register word form one group and move
in one access, with a byte lane per active element. If memory and
register offsets differ, a word takes two accesses. A group starts at
an active element, so a page fault is reported for the right one. A
group must lie in cacheable memory and pass the PMP as a whole 8-byte
word. If it does not, nothing is accessed and the rest of the
instruction goes one element at a time: device registers see each
element once at its own width, and a PMP boundary inside a word faults
on the exact element. `vls_pack_directed.S` compares every offset,
width, `vl`, `vstart` and mask with a scalar model.

Interrupt latency: a vector arithmetic op delays an
interrupt by at most its own cycle count (max 5,124 cycles,
`vdiv` e8 m8 vl=512). A vector load/store in MEM also blocks
interrupt injection while it runs: 2 cycles per active
element, element group or segment field (3 with `SRAM_OREG` when it reads the
VRF: stores and indexed accesses), 1 per skipped element, *nf* per
segment element for write-out, plus page-table walks on TLB
misses. Without misses the worst case is 1,537 cycles (a
segment load moving 512 fields: 2 cycles per field plus 1
write-out cycle per field, plus the final cycle; 2,049 for an
indexed one with `SRAM_OREG`); an aligned
unmasked `vle8.v` with vl=512 takes 129 from cacheable memory.

**Cycle counts** (vector unit, from `start` to `done`
inclusive; `vec_tb` prints these probes; N = elements in
`[vstart, vl)`):

| Op class | Cycles |
|---|---|
| integer ALU, compare, mask, fixed-point, shift, slide, merge, gather .vx/.vi, iota, id, compress, cpop/first | N + 4 (e.g. `vadd.vv` e8 m8 vl=512: 516; e64 m1 vl=8: 12) |
| `vrgather.vv` / `vrgatherei16` | 2N + 4 (e32 m1 vl=16: 36) |
| reductions | N + 6 (e32 m1 vl=16: 22) |
| multiply family (incl. widening, MAC, `vsmul`) | N + 7 (#112) |
| divide/remainder | (SEW+2)N + 4 (e8 vl=64: 644; e64 vl=8: 532) |
| `vfadd`, `vfsub`, `vfrsub`, `vfmul` / single-width `vfmacc` family | N + 8 / N + 10 (#112) |
| other FP | per element, the sum of its sub-steps (above) |
| `vmv<nr>r.v` | 8*nr + 4 (68 for nr=8) |
| `vmv.x.s`, `vfmv.f.s` | 4 |
| masked-off element | 1 (no sub-unit) |

The core adds no further cycles: the op occupies EX for
exactly these cycles. MEM vector loads/stores take 2 cycles
per active element, element group or field, 1 per skipped
(masked-off or below `vstart`) element or group, plus *nf* write-out cycles per
element for segment loads and 1 final cycle.
