// instret is exact however full the pipeline is: a read behind a
// divide (older instructions already counted) and one behind a run of
// back-to-back instructions differ by exactly the instructions between
// them; a write of minstret is read back unchanged by the next one.
// Exit 0 = pass, else check number (low 4 bits) and the value read.
    .option norvc
    .text
    .globl _start
_start:
    li s0, 0
    li s1, 77
    li s2, 7
    .balign 64
    // drained: a divide holds EX until everything older has retired
    div s3, s1, s2
    csrr t0, instret
    addi s4, s4, 1
    addi s4, s4, 1
    addi s4, s4, 1
    addi s4, s4, 1
    csrr t1, instret             // 5 later
    .balign 64
    div s3, s1, s2
    div s3, s3, s2
    csrr t2, instret
    sub a1, t1, t0
    li a2, 5
    slli a3, a1, 4
    ori a3, a3, 1
    bne a1, a2, 9f
    // write, then read: the value written, plus the instructions between
    addi s4, s4, 1
    addi s4, s4, 1
    csrw minstret, x0
    csrr t3, minstret
    addi s4, s4, 1
    addi s4, s4, 1
    csrr t4, minstret
    slli a3, t3, 4
    ori a3, a3, 2
    bne t3, x0, 9f
    li a2, 3
    slli a3, t4, 4
    ori a3, a3, 3
    bne t4, a2, 9f
    li a3, 0
9:  li t6, 0x10000000
    sd a3, 0(t6)
2:  j 2b
