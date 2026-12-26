// Target buffer (#138): a jump target's instructions must come from the
// right context. The same function offset holds different code at three
// physical pages, each returning its own number.
//  1: S-mode, two VAs that differ only in high bits (0x40000138 and
//     0x80000138) and map to different pages, called in turn.
//  2: S-mode calls VA 0x600138 (mapped to page 0x200000), then traps to
//     M, which calls address 0x600138 untranslated.
//  3: back in S after the MRET, VA 0x600138 again.
// Exit value: 0 = pass, else the number of the failing test.
    .option norvc
    .text
    .globl _start
.equ EXIT, 0x10000000
.equ ROOT, 0x100000
.equ L1A,  0x101000                  // VA 0: identity, except 0x600000
.equ L1B,  0x102000                  // VA 0x40000000 -> 0x200000
.equ L1C,  0x103000                  // VA 0x80000000 -> 0x400000
.equ FN,   0x138
.equ LEAF, 0xcf                      // V R W X A D

.macro PTE table, index, pa, flags
    li t0, \table + 8 * \index
    li t1, (\pa >> 2) | \flags
    sd t1, 0(t0)
.endm
.macro PUTFN page, value             // li a0, value; ret
    li t0, \page + FN
    li t1, 0x00000513 | (\value << 20)
    sw t1, 0(t0)
    li t1, 0x00008067
    sw t1, 4(t0)
.endm
.macro CALL addr, want
    li t3, \addr + FN
    jalr ra, 0(t3)
    li t4, \want
    bne a0, t4, fail
.endm

_start:
    la t0, handler
    csrw mtvec, t0
    li s2, 0                         // 1: the handler reports s0
    li t0, -1
    csrw pmpaddr0, t0
    li t0, 0x1f
    csrw pmpcfg0, t0
    PUTFN 0x200000, 1
    PUTFN 0x400000, 2
    PUTFN 0x600000, 3
    PTE ROOT, 0, L1A, 1
    PTE ROOT, 1, L1B, 1
    PTE ROOT, 2, L1C, 1
    PTE L1A, 0, 0, LEAF
    PTE L1A, 3, 0x200000, LEAF
    PTE L1B, 0, 0x200000, LEAF
    PTE L1C, 0, 0x400000, LEAF
    fence.i
    li t0, (8 << 60) | (ROOT >> 12)
    csrw satp, t0
    sfence.vma
    li t0, 3 << 11
    csrc mstatus, t0
    li t0, 1 << 11                   // MPP = S
    csrs mstatus, t0
    la t0, smode
    csrw mepc, t0
    mret

smode:
    li s0, 1
    li s1, 6
1:  CALL 0x40000000, 1
    CALL 0x80000000, 2
    addi s1, s1, -1
    bnez s1, 1b
    li s0, 2
    CALL 0x600000, 1
    CALL 0x600000, 1
    ecall                            // jumps behind it, in EX at the trap
    .rept 4
    j .+4
    .endr
    li s0, 3
    CALL 0x600000, 1
    CALL 0x600000, 1
    li s0, 0
fail:
    li s2, 1                         // report through M
    ecall

    .balign 128
handler:
    bnez s2, 1f
    CALL 0x600000, 3
    csrr t0, mepc
    addi t0, t0, 4
    csrw mepc, t0
    mret
1:  li t0, EXIT
    sd s0, 0(t0)
2:  j 2b
