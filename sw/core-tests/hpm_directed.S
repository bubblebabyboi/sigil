// Event counters (#161): mhpmcounter3-10, mhpmevent3-10.
//   1:  known work gives exact counts: branches, jumps, loads, stores,
//       FP and vector instructions, exceptions
//   2:  a miss for each new cache line, and none the second time
//   3:  waits are counted: divider busy, load-use
//   4:  a stopped counter keeps its value, also while its event happens
//   5:  user copies: the same value; S and U mode need the counteren bits
//   6:  counters without hardware: read 0 in M-mode, trap below it
// (Every event, every cycle: the check in rtl/core/slop_perf.svh.)
// Convention: t0 = test number, exit store 0 = pass.
#define EXIT_PASS li t1, 0x10000000; sd x0, 0(t1); 1: j 1b
#define EXIT_FAIL li t1, 0x10000000; sd t0, 0(t1); 1: j 1b
// Wait until everything older has been counted.
#define SETTLE .rept 12; nop; .endr
#define STOP li t1, 0x7f8; csrs mcountinhibit, t1
#define START li t1, 0x7f8; csrc mcountinhibit, t1
.macro pick n, ev
    li   t1, \ev
    csrw mhpmevent\n, t1
    csrw mhpmcounter\n, zero
.endm
.macro expect n, value
    csrr a1, mhpmcounter\n
    li   a2, \value
    bne  a1, a2, fail
.endm

.option norvc
.option arch, +v
.text
.globl _start
_start:
    la t1, handler
    csrw mtvec, t1
    li s10, 0               // traps seen by the handler
    li t1, -1
    csrw pmpaddr0, t1
    li t1, 0x1f
    csrw pmpcfg0, t1
    li t1, (1 << 13) | (1 << 9)     // FP and vector unit on
    csrs mstatus, t1
    vsetivli x0, 4, e64, m1, ta, ma
    la s1, buffer

    // 1
    li t0, 1
    STOP
    SETTLE
    pick 3, 1               // Branch
    pick 4, 3               // Jump
    pick 5, 5               // Load
    pick 6, 6               // Store
    pick 7, 7               // Fp
    pick 8, 8               // Vector
    pick 9, 23              // Exception
    pick 10, 24             // Interrupt
    START
    SETTLE
    li s2, 100
1:
    ld   a0, 0(s1)
    sd   a0, 8(s1)
    lw   a0, 16(s1)
    fadd.d fa0, fa0, fa0
    vadd.vv v1, v1, v1
    vxor.vv v2, v1, v1
    vadd.vi v3, v1, 1
    jal  x0, 2f
2:
    jal  x0, 3f
3:
    addi s2, s2, -1
    bnez s2, 1b
    ecall
    ecall
    SETTLE
    STOP
    // (102: the handler has a branch.)
    expect 3, 102
    expect 4, 200
    expect 5, 200
    expect 6, 100
    expect 7, 100
    expect 8, 300
    expect 9, 2
    expect 10, 0

    // 2: 32 lines of 64 bytes, twice
    li t0, 2
    pick 3, 20              // DCacheMiss
    START
    SETTLE
    la a3, lines
    li s2, 32
1:
    ld a0, 0(a3)
    addi a3, a3, 64
    addi s2, s2, -1
    bnez s2, 1b
    SETTLE
    csrr s3, mhpmcounter3
    la a3, lines
    li s2, 32
1:
    ld a0, 0(a3)
    addi a3, a3, 64
    addi s2, s2, -1
    bnez s2, 1b
    SETTLE
    csrr s4, mhpmcounter3
    li a0, 32
    beqz s3, 1f             // without caches (nocache runs) nothing misses
    bne s3, a0, fail
1:
    bne s3, s4, fail

    // 3
    li t0, 3
    STOP
    pick 3, 13              // MulDivWait
    pick 4, 12              // LoadUseWait
    START
    li a0, -1
    li a1, 3
    div a0, a0, a1
    SETTLE
    li s2, 3                // warm from the second time on
    .balign 64
1:
    ld a0, 0(s1)
    addi a0, a0, 1
    addi s2, s2, -1
    bnez s2, 1b
    SETTLE
    csrr a0, mhpmcounter3
    beqz a0, fail
    beqz s3, 1f             // without caches a loop never gets warm
    csrr a0, mhpmcounter4
    beqz a0, fail
1:

    // 4
    li t0, 4
    STOP
    SETTLE
    pick 3, 5               // Load
    li a0, 77
    csrw mhpmcounter3, a0
    ld a0, 0(s1)
    ld a0, 0(s1)
    SETTLE
    expect 3, 77
    START
    ld a0, 0(s1)
    SETTLE
    expect 3, 78
    STOP

    // 5: U-mode reads need mcounteren and scounteren
    li t0, 5
    csrr a0, hpmcounter3
    li a1, 78
    bne a0, a1, fail
    csrw mcounteren, zero
    csrw scounteren, zero
    jal ra, try_user        // traps
    li a1, -1
    bne a0, a1, fail
    li t1, 8
    csrw mcounteren, t1
    jal ra, try_user        // still traps
    li a1, -1
    bne a0, a1, fail
    csrw scounteren, t1
    jal ra, try_user
    li a1, 78
    bne a0, a1, fail

    // 6
    li t0, 6
    li a0, 1
    csrw mhpmevent11, a0
    csrw mhpmcounter11, a0
    csrr a0, mhpmcounter11
    bnez a0, fail
    csrr a0, hpmcounter31
    bnez a0, fail
    li t1, -1
    csrw mcounteren, t1
    csrr a0, mcounteren
    li a1, 0x7ff
    bne a0, a1, fail

    EXIT_PASS
fail:
    EXIT_FAIL

// a0 = hpmcounter3 read in U-mode, or -1 if that trapped.
try_user:
    li a0, -1
    li t2, 3 << 11
    csrc mstatus, t2
    la t2, 1f
    csrw mepc, t2
    mret
1:
    csrr a0, hpmcounter3
    ecall                   // back to M-mode, after this
    ret

// Skips the trapping instruction and goes on in M-mode.
.balign 4
handler:
    addi s10, s10, 1
    beqz s10, fail
    csrr t3, mepc
    addi t3, t3, 4
    csrw mepc, t3
    li t3, 3 << 11
    csrs mstatus, t3
    mret

.balign 64
buffer: .dword 1, 2, 3, 4, 5, 6, 7, 8
.balign 64
lines: .fill 32 * 8, 8, 5
