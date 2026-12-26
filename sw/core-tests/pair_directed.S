// Two instructions per cycle (#58): what one lane may and may not do to
// the other. Every sequence runs at four fetch offsets (0 to 3 leading
// c.nop), so that each pair is seen both together and split, and twice,
// so that the second run comes from a warm cache.
//   1-2:   results and register hazards inside and around a pair: read
//          after write, write after write, load-use, multiply (low and
//          high), ALU before and after a load/store
//   3:     FP loads and stores next to ALU instructions
//   4:     an ALU instruction behind a taken branch, a mispredicted one,
//          a jump and a return does not execute; one before it does
//   5-6:   a trapping load, store, ecall or illegal instruction next to an
//          ALU instruction: the older one has completed exactly once, the
//          younger one runs exactly once after the handler
//   7:     minstret counts every instruction of paired code, also when the
//          second one of a pair traps
//   8:     calls and returns as the second instruction of a cycle
// Convention: t0 = test number, exit store 0 = pass.
#define EXIT_PASS li t1, 0x10000000; sd x0, 0(t1); 1: j 1b
#define EXIT_FAIL li t1, 0x10000000; sd t0, 0(t1); 1: j 1b
#define HANDLER_N 10

.macro EXPECT reg, val
    li t1, \val
    bne \reg, t1, fail
.endm
// Runs \body at four offsets, twice.
.macro SWEEP body
    li s11, 2
77:
    .irp n, 0, 1, 2, 3
    .balign 16
    .rept \n
    c.nop
    .endr
    \body
    .endr
    addi s11, s11, -1
    bnez s11, 76f
    j 78f
76: j 77b
78:
.endm

.macro B_HAZ
    li a0, 5
    li a1, 7
    la s1, data
    addi a2, a0, 1          // 6
    addi a3, a2, 1          // reads the older one: 7
    add  a4, a2, a3         // 13
    li   a5, 1
    li   a5, 2              // same destination: the younger wins
    addi a5, a5, 40         // 42
    sd   a4, 0(s1)
    addi a6, a0, 10         // 15, behind a store
    ld   a7, 0(s1)          // 13
    addi s2, a1, 1          // 8, behind a load
    add  s3, a7, s2         // load-use, one operand from each lane: 21
    addi s4, a0, 2          // 7
    ld   s5, 0(s1)
    add  s6, s5, s4         // 20
    ld   s7, 0(s1)
    addi s7, s7, 1          // 14: read and written behind a load
    EXPECT a3, 7
    EXPECT a4, 13
    EXPECT a5, 42
    EXPECT a6, 15
    EXPECT s3, 21
    EXPECT s6, 20
    EXPECT s7, 14
.endm

.macro B_MUL
    li a0, -3
    li a1, 5
    li a2, 100
    mul  a3, a0, a1         // -15
    addi a4, a2, 1          // 101
    add  a5, a3, a4         // 86
    mulh a6, a0, a1         // -1
    addi a7, a2, 2          // 102
    add  s2, a6, a7         // 101
    addi s3, a2, 3          // 103
    mulhu s4, a0, a1        // 4
    add  s5, s4, s3         // 107
    mulhu s6, a0, a1
    mv   s7, s6             // 4
    mulhu s4, a0, a1        // lui has no source, but its immediate has
    addi s9, a2, 0          // x20 (s4) where rs1 would be
    lui  s9, 0xa0
    addi s8, a2, 0
    lui  s10, 0xa0
    addi s8, a2, 0
    mul  s8, s8, a1         // 500
    addi s8, s8, 1
    EXPECT a5, 86
    EXPECT s2, 101
    EXPECT s5, 107
    EXPECT s7, 4
    EXPECT s8, 501
    EXPECT s9, 0xa0000
    EXPECT s10, 0xa0000
.endm

.macro B_FP
    la s1, data
    li a0, 0x1234
    li a2, 0
    sd a0, 8(s1)
    sd zero, 16(s1)
    addi a2, a2, 1
    fld fa0, 8(s1)
    addi a2, a2, 1
    fsd fa0, 16(s1)         // data straight from the load
    addi a2, a2, 1
    ld a3, 16(s1)
    sd zero, 32(s1)
    sd zero, 40(s1)
    csrr s2, mscratch       // issues alone, so the next two are a pair:
    addi s2, zero, 1        // an FP store behind an ALU instruction
    fsd fa0, 32(s1)
    csrr s2, mscratch
    addi s2, zero, 2
    fsd fa0, 40(s1)
    ld s3, 32(s1)
    ld s4, 40(s1)
    fld fa1, 8(s1)
    addi x11, a2, 5         // x11, not f11: 8
    fmv.x.d a4, fa1
    addi a5, a2, 1          // rd/rs numbers of fa5 = f15 = a5
    fmv.d.x fa5, a5         // 4
    addi a5, a5, 1          // 5
    fsd fa5, 24(s1)
    addi a5, a5, 1          // 6
    ld a6, 24(s1)
    EXPECT a3, 0x1234
    EXPECT a4, 0x1234
    EXPECT s3, 0x1234
    EXPECT s4, 0x1234
    EXPECT a1, 8
    EXPECT a6, 4
    EXPECT a5, 6
    EXPECT a2, 3
.endm

// s2: instructions that must run, s3: that must not. The branch at 3:
// changes direction every time, so it is mispredicted often.
.macro B_FLOW
    li s2, 0
    li s3, 0
    li s4, 6
1:  addi s2, s2, 1
    bnez s4, 2f
    addi s3, s3, 1
2:  andi a0, s4, 1
    addi s2, s2, 1
3:  beqz a0, 4f
    addi s2, s2, 16         // three times (s4 odd)
    j 5f
    addi s3, s3, 1
4:  addi s2, s2, 1          // three times (s4 even)
5:  la a1, 6f
    addi s2, s2, 1
    jr a1
    addi s3, s3, 1
    addi s3, s3, 1
6:  addi s4, s4, -1
    addi s2, s2, 1
    bnez s4, 1b
    addi s2, s2, 1
    EXPECT s3, 0
    EXPECT s2, 6*4 + 3*16 + 3 + 1
.endm

// s2 counts older instructions, s3 younger ones, s5 traps.
.macro B_TRAP insn:vararg
    li s2, 0
    li s3, 0
    li s5, 0
    la s1, data
    addi s2, s2, 1
    \insn
    addi s3, s3, 1
    addi s2, s2, 1
    addi s2, s2, 1
    \insn
    addi s3, s3, 1
    \insn
    addi s3, s3, 1
    EXPECT s2, 3
    EXPECT s3, 3
    EXPECT s5, 3
.endm
.macro B_TLOAD
    B_TRAP lw a0, 1(s1)
.endm
.macro B_TSTORE
    B_TRAP sd a0, 4(s1)
.endm
.macro B_TECALL
    B_TRAP ecall
.endm
.macro B_TILL
    B_TRAP .4byte 0xffffffff
.endm

.macro B_COUNT
    la s1, data
    csrr a0, minstret
    addi a1, a1, 1          // 12 instructions up to and with the csrr
    addi a2, a2, 1
    ld   a3, 0(s1)
    addi a4, a4, 1
    addi a5, a5, 1
    sd   a5, 0(s1)
    mul  a6, a5, a4
    addi a7, a7, 1
    beq  zero, zero, 1f
    addi a7, a7, 1          // squashed, not counted
1:  addi a7, a7, 1
    csrr s4, minstret
    sub  s4, s4, a0
    EXPECT s4, 11
    csrr a0, minstret
    addi a1, a1, 1
    lw   a3, 1(s1)          // traps: does not count, the handler does
    addi a2, a2, 1
    csrr s4, minstret
    sub  s4, s4, a0
    EXPECT s4, 3 + HANDLER_N
.endm

.macro B_CALL
    li s2, 0
    addi s2, s2, 1
    call f1
    addi s2, s2, 1
    addi s2, s2, 1
    call f1
    addi s2, s2, 1
    EXPECT s2, 4 + 2*110
.endm

    .text
    .globl _start
_start:
    la t1, handler
    csrw mtvec, t1
    li t1, 1 << 13                  // FS = Initial
    csrs mstatus, t1
    li t0, 1
    SWEEP B_HAZ
    li t0, 2
    SWEEP B_MUL
    li t0, 3
    SWEEP B_FP
    li t0, 4
    SWEEP B_FLOW
    li t0, 5
    SWEEP B_TLOAD
    SWEEP B_TSTORE
    li t0, 6
    SWEEP B_TECALL
    SWEEP B_TILL
    li t0, 7
    SWEEP B_COUNT
    li t0, 8
    SWEEP B_CALL
    EXIT_PASS
fail:
    EXIT_FAIL

f1: addi s9, s9, 0
    mv s6, ra
    addi s2, s2, 100
    call f2
    mv ra, s6
    addi s2, s2, 5
    ret
f2: addi s2, s2, 5
    ret

// Skips the trapping instruction (always 4 bytes here): HANDLER_N
// instructions with the mret.
    .option push
    .option norvc
    .balign 4
handler:
    csrw mscratch, t1
    csrr t1, mepc
    addi t1, t1, 4
    addi s5, s5, 1
    csrw mepc, t1
    addi s8, s8, 1
    addi s9, s9, 1
    addi s10, s10, 1
    csrr t1, mscratch
    mret
    .option pop

    .data
    .balign 64
data: .dword 0, 0, 0, 0, 0, 0, 0, 0
