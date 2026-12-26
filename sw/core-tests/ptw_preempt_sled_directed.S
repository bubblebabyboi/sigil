// Data-miss preemption of a fetch walk at every one of its reads (issue
// #73 oops review; ptw_preempt_directed.S meets it at the first one).
//
// Page A ends with `jr t6`: IF falls through into page B (jumps resolve
// in EX) and starts its walk, then the jump lands in a NOP sled that
// runs N NOPs before a load from VA_D (under root[1]), while the
// abandoned walk goes on. The load misses the TLB and preempts the walk,
// or starts its own walk right after it.
//   phase 0: only the code L0 table is uncached, sled in page A
//            (TLB hit).
//   phase 1: all tables uncached, sled in page A.
//   phase 2: as phase 1, with the sled entered through VA_C, another
//            mapping of page A that is not in the TLB: its fetch walk
//            follows page B's.
//   phase 3: as phase 1, and page B is unmapped, so its walk ends in a
//            page fault that must vanish.
// N = 0, 2, .., 126. A stale PTE taken by the next walk gives a page
// fault on a valid address or wrong data (0x1FF). Exit code 0 = pass;
// otherwise 0x100 | mcause, plus (variant << 12), (iter << 20),
// (phase << 24).
    .option norvc
    .text
    .globl _start

.equ PT_ROOT,  0x20020000    // table set 1: uncached RAM in core_tb's map
.equ PT_L1A,   0x20021000
.equ PT_L0A,   0x20022000
.equ PT_L1D,   0x20023000
.equ PT_L0D,   0x20024000
.equ PT2_ROOT, 0x00100000    // table set 2: cacheable, beyond the image
.equ PT2_L1A,  0x00101000
.equ PT2_L1D,  0x00102000
.equ PT2_L0D,  0x00103000
.equ VA_A,     0x200000      // code: page A, page B
.equ VA_C,     0x208000      // page A again
.equ VA_A3,    0x210000      // phase 3: page A, then nothing
.equ VA_D,     0x40000000    // data page (root[1])
.equ SLED,     128           // NOPs
.equ MAGIC,    0x5a5a1234
.equ ITERS,    4
.equ NVAR,     64            // N = 2 * variant
.equ NPHASE,   4

.macro PTR tbl, idx, next    // table pointer
    li t1, (\next >> 2) | 0x01
    li t2, \tbl + \idx * 8
    sd t1, 0(t2)
.endm
.macro LEAF tbl, idx, label, flags
    la t1, \label
    srli t1, t1, 2
    ori t1, t1, \flags
    li t2, \tbl + \idx * 8
    sd t1, 0(t2)
.endm

_start:
    la t1, m_handler
    csrw mtvec, t1
    li t1, -1
    csrw pmpaddr15, t1
    li t1, 0x1f
    slli t1, t1, 56
    csrw pmpcfg2, t1
    li t1, PT_ROOT
    li t2, PT_ROOT + 0x5000
1:  sd x0, 0(t1)
    addi t1, t1, 8
    bltu t1, t2, 1b
    li t1, PT2_ROOT
    li t2, PT2_ROOT + 0x4000
1:  sd x0, 0(t1)
    addi t1, t1, 8
    bltu t1, t2, 1b
    PTR PT_ROOT, 0, PT_L1A
    PTR PT_ROOT, 1, PT_L1D
    PTR PT_L1A, 1, PT_L0A        // VA 2M..4M
    PTR PT_L1D, 0, PT_L0D
    PTR PT2_ROOT, 0, PT2_L1A
    PTR PT2_ROOT, 1, PT2_L1D
    PTR PT2_L1A, 1, PT_L0A       // the one uncached level
    PTR PT2_L1D, 0, PT2_L0D
    // Flags: V1 R2 W4 X8 A64 D128.
    LEAF PT_L0A, 0, page_a, 0xCB
    LEAF PT_L0A, 1, page_b, 0xCB
    LEAF PT_L0A, 8, page_a, 0xCB
    LEAF PT_L0A, 16, page_a, 0xCB
    LEAF PT_L0D, 0, page_d, 0xC7
    LEAF PT2_L0D, 0, page_d, 0xC7
    fence.i
    li s2, 0                      // iteration
    li s3, 0                      // phase
    li s6, 0                      // variant
    li s5, VA_D
    j enter

// ECALL from S ends one pass; a0 must hold MAGIC.
m_handler:
    csrr t1, mcause
    li t2, 9
    bne t1, t2, m_fail
    li t2, MAGIC
    bne a0, t2, m_bad
    addi s6, s6, 1
    li t2, NVAR
    bltu s6, t2, enter
    li s6, 0
    addi s2, s2, 1
    li t2, ITERS
    bltu s2, t2, enter
    li s2, 0
    addi s3, s3, 1
    li t2, NPHASE
    bltu s3, t2, enter
    li t1, 0x10000000
    sd x0, 0(t1)
1:  j 1b
m_bad:
    li t1, 0xFF                   // wrong data, no trap
m_fail:
    ori t0, t1, 0x100
    slli t2, s6, 12
    or t0, t0, t2
    slli t2, s2, 20
    or t0, t0, t2
    slli t2, s3, 24
    or t0, t0, t2
    li t1, 0x10000000
    sd t0, 0(t1)
1:  j 1b

enter:
    li t2, PT_ROOT >> 12
    bnez s3, 1f
    li t2, PT2_ROOT >> 12
1:  li t1, 8
    slli t1, t1, 60
    or t2, t2, t1
    csrw satp, t2
    sfence.vma                    // cold TLB
    li a0, 0
    li t1, VA_A
    mv t6, t1
    li t4, 2
    bltu s3, t4, 2f
    li t6, VA_C
    beq s3, t4, 2f
    li t1, VA_A3
    mv t6, t1
2:  li t4, 0xFFC                  // enter at page A's last word
    add t1, t1, t4
    csrw mepc, t1
    addi t6, t6, SLED * 4         // t6: N NOPs before the load
    slli t2, s6, 3
    sub t6, t6, t2
    li t1, (3 << 11)
    csrc mstatus, t1
    li t1, (1 << 11)              // MPP = S
    csrs mstatus, t1
    mret

    .balign 4096
page_a:
    .rept SLED
    nop
    .endr
    ld a0, 0(s5)
    ecall
    .skip 0x1000 - SLED * 4 - 12
    jr t6
page_b:                           // only ever fetched on the wrong path
    ecall
    .skip 0x1000 - 4

    .balign 4096
page_d:
    .dword MAGIC
    .skip 4096 - 8
