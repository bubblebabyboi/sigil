// Fetch access fault right after a fetch page fault, and the other way
// round (#53 review): the kind, cause and address of a fetch fault must
// not come from the fetch before it.
//  1: S (Sv39) jumps to an unmapped VA: instruction page fault (12),
//     delegated to S. stvec points at a word PMP denies to S, so the
//     first fetch of the handler takes an instruction access fault (1)
//     to M: mcause 1, mtval = the denied word, MPP = S.
//  2: the S trap state of the first fault: scause 12, stval and sepc =
//     the unmapped VA.
//  3: S jumps to the denied word: access fault (1) to M; M returns to
//     the unmapped VA: page fault (12), this time to M, mtval = the VA.
// Each step runs twice, the second time with the code in the I$.
// t0 = test number, exit store 0 = pass.
    .option norvc
    .text
    .globl _start

.equ PGROOT, 0x100000
.equ VA_UN,  0x40000000        // root[1]: unmapped

_start:
    li t0, 1
    la t1, handler_m
    csrw mtvec, t1
    // PMP: entry 0 NA4 over s_bad with no permissions (S denied),
    // entry 15 catch-all RWX.
    la t1, s_bad
    srli t1, t1, 2
    csrw pmpaddr0, t1
    li t1, -1
    csrw pmpaddr15, t1
    li t1, 0x10                    // A = NA4, no R/W/X
    csrw pmpcfg0, t1
    li t1, 0x1f
    slli t1, t1, 56
    csrw pmpcfg2, t1
    // root[0]: 1 GiB identity leaf, RWX A D.
    li t1, PGROOT
    li t2, PGROOT + 0x1000
1:  sd x0, 0(t1)
    addi t1, t1, 8
    blt t1, t2, 1b
    li t1, PGROOT
    li t2, 0xCF
    sd t2, 0(t1)
    li t1, (8 << 60) | (PGROOT >> 12)
    csrw satp, t1
    sfence.vma
    la t1, s_bad
    csrw stvec, t1
    li s1, 2                       // passes
again:
    li t0, 1
    li t1, (1 << 12)               // instruction page fault -> S
    csrw medeleg, t1
    la s2, after1
    li a1, VA_UN
    j to_s

after1:
    li t1, 1
    bne a2, t1, fail
    la t1, s_bad
    bne a3, t1, fail
    bne a4, t1, fail
    li t1, 1
    bne a5, t1, fail
    li t0, 2
    csrr a2, scause
    li t1, 12
    bne a2, t1, fail
    csrr a2, stval
    li t1, VA_UN
    bne a2, t1, fail
    csrr a2, sepc
    bne a2, t1, fail

    li t0, 3
    csrw medeleg, x0
    la s2, after3a
    la a1, s_bad
    j to_s
after3a:
    li t1, 1
    bne a2, t1, fail
    la t1, s_bad
    bne a3, t1, fail
    la s2, after3b
    li t1, VA_UN
    csrw mepc, t1                  // MPP is still S
    mret
after3b:
    li t1, 12
    bne a2, t1, fail
    li t1, VA_UN
    bne a3, t1, fail
    bne a4, t1, fail
    addi s1, s1, -1
    bnez s1, again
    li t1, 0x10000000
    sd x0, 0(t1)
1:  j 1b
fail:
    li t1, 0x10000000
    sd t0, 0(t1)
1:  j 1b

to_s:                              // enter S at s_jump, which jumps to a1
    la t1, s_jump
    csrw mepc, t1
    li t1, (3 << 11)
    csrc mstatus, t1
    li t1, (1 << 11)
    csrs mstatus, t1
    mret

s_jump:
    nop
    nop
    jr a1
1:  j 1b

    .balign 64
s_bad:                             // never executes (PMP denies S)
    j s_bad

    .balign 64
handler_m:
    csrr a2, mcause
    csrr a3, mtval
    csrr a4, mepc
    csrr a5, mstatus
    srli a5, a5, 11
    andi a5, a5, 3
    jr s2
