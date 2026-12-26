// Block timer (#115): CSRs 0xCC0 (cycles since reset) and 0xCC1 (traps
// taken: interrupts in bits 31:0, exceptions in bits 63:32).
//   1:  the clock advances between two adjacent reads
//   2:  a read does not run early next to older work: n dependent
//       additions take at least n cycles more than none (exact counts
//       need warm caches: sw/examples/block_timer)
//   3:  a read waits for an older divide and for an older load
//   4:  writes trap and change nothing; csrr forms that do not write work
//   5:  stopping and writing mcycle does not touch the timer
//   6:  an exception adds one to the upper half of 0xCC1 only
//   7:  an interrupt adds one to the lower half only
//   8:  S and U mode: readable only with the TM bit of mcounteren (and
//       scounteren for U), like the time CSR
// Convention: t0 = test number, exit store 0 = pass.
#define EXIT_PASS li t1, 0x10000000; sd x0, 0(t1); 1: j 1b
#define EXIT_FAIL li t1, 0x10000000; sd t0, 0(t1); 1: j 1b
#define TIME 0xcc0
#define TRAPS 0xcc1

.option norvc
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

    // 1: s3 = the smallest cost of a read
    li t0, 1
    li s2, 4
    li s3, -1
1:
    .balign 64
    csrr a0, TIME
    csrr a1, TIME
    bgeu a0, a1, fail
    sub  a1, a1, a0
    minu s3, s3, a1
    addi s2, s2, -1
    bnez s2, 1b

    // 2
    li t0, 2
    li s2, 4
1:
    .balign 64
    csrr a0, TIME
    .rept 16
    addi a2, a2, 1
    .endr
    csrr a1, TIME
    sub  a1, a1, a0
    sub  a1, a1, s3
    li   t1, 16
    bltu a1, t1, fail
    addi s2, s2, -1
    bnez s2, 1b

    // 3: the quotient is ready before the clock is read
    li t0, 3
    li a4, -1
    li a5, 3
    la s6, data
    li s2, 3
1:
    .balign 64
    csrr a0, TIME
    divu a2, a4, a5
    csrr a1, TIME
    ld   a6, 0(s6)
    csrr a7, TIME
    addi s2, s2, -1
    bnez s2, 1b
    sub  a1, a1, a0
    li   t1, 5
    bleu a1, t1, fail
    li   t1, 0x1122334455667788
    bne  a6, t1, fail

    // 4
    li t0, 4
    csrr a0, TRAPS
    csrw TIME, x0
    csrw TRAPS, x0
    csrrs a1, TIME, a0      // rs1 is not x0: a write attempt
    csrrci a1, TRAPS, 1
    li   t1, 4
    bne  s10, t1, fail
    csrrs a1, TIME, x0
    csrrci a1, TIME, 0
    bne  s10, t1, fail
    csrr a1, TIME
    beqz a1, fail

    // 6 (counts the four traps of test 4)
    li t0, 6
    csrr a1, TRAPS
    sub  a1, a1, a0
    li   t1, 4
    slli t1, t1, 32
    bne  a1, t1, fail

    // 5
    li t0, 5
    csrr a0, TIME
    csrwi mcountinhibit, 1
    csrw mcycle, x0
    .rept 32
    addi a2, a2, 1
    .endr
    csrr a1, TIME
    csrwi mcountinhibit, 0
    sub  a1, a1, a0
    li   t1, 32
    bltu a1, t1, fail
    li   t1, 1000
    bgtu a1, t1, fail

    // 7: the harness drives the interrupt pins from a store here
    li t0, 7
    csrr a0, TRAPS
    li   t1, 0x8
    csrw mie, t1
    li   s7, 0x10000008
    li   t2, 0x8
    sd   t2, 0(s7)          // software interrupt pending
    csrsi mstatus, 8
    .rept 40
    nop
    .endr
    csrci mstatus, 8
    csrr a1, TRAPS
    sub  a1, a1, a0
    li   t1, 1
    bne  a1, t1, fail

    // 8: a7 = expected traps; each mode reads both registers
    li t0, 8
    li s8, 0
modes:                      // s8 bit 0: mcounteren.TM, 1: scounteren.TM, 2: U
    andi t1, s8, 1
    slli t1, t1, 1
    csrw mcounteren, t1
    andi t1, s8, 2
    csrw scounteren, t1
    li   t1, 0x1800
    csrc mstatus, t1
    andi t1, s8, 4
    bnez t1, 1f
    li   t1, 0x800
    csrs mstatus, t1
1:  la   t1, stub
    csrw mepc, t1
    li   s10, 0
    mret
stub:
    csrr a0, TIME
    csrr a1, TRAPS
    li   s9, 1
    ecall
back:                       // handler returns here in M mode
    li   a7, 2
    andi t1, s8, 1
    beqz t1, 2f             // no mcounteren.TM: both trap
    andi t1, s8, 4
    beqz t1, 1f             // S mode: allowed
    andi t1, s8, 2
    beqz t1, 2f             // U mode without scounteren.TM
1:  li   a7, 0
2:  bne  s10, a7, fail
    addi s8, s8, 1
    li   t1, 8
    bne  s8, t1, modes

    EXIT_PASS
fail:
    EXIT_FAIL

    .balign 4
handler:
    csrr t3, mcause
    bltz t3, irq
    li   t4, 2
    beq  t3, t4, skip
    li   t4, 8              // ecall from U or S: back to M mode
    beq  t3, t4, leave
    li   t4, 9
    beq  t3, t4, leave
    j    fail
skip:
    addi s10, s10, 1
    csrr t3, mepc
    addi t3, t3, 4
    csrw mepc, t3
    mret
irq:
    sd   x0, 0(s7)
    ld   t3, 0(s6)          // the pin has dropped before the return
    mret
leave:
    li   t3, 0x1800
    csrs mstatus, t3
    la   t3, back
    csrw mepc, t3
    mret

    .data
    .balign 8
data:
    .dword 0x1122334455667788
