// Interrupts around the instructions of slop_crypto_pipe (#207). Run
// once per timer-IRQ offset, so the interrupt arrives in every cycle of
// a chain in which each result feeds the next instruction. The handler
// uses the unit as well. The interrupted chain must end with the result
// of a reference run with interrupts disabled, and with the value worked
// out from the golden model (bext_golden.h).
// Convention: t0 = test number, exit store 0 = pass.
// s9 = interrupt count, s10 = mcause, s11 = mepc (the handler touches
// only t4/t5 and these).
    .text
    .globl _start
_start:
    la t1, handler
    csrw mtvec, t1
    li s9, 0
    li a0, (1 << 7)               // MTIE
    csrs mie, a0
    csrsi mstatus, 0x8            // MIE: the harness raises the IRQ
    jal ra, chain                 // interrupted run
    csrci mstatus, 0x8
    csrw mie, x0
    mv s0, a0
    mv s1, a1
    jal ra, chain                 // reference run, no interrupts

    // ---- 1: exactly one machine-timer interrupt, inside the chain
    li t0, 1
    li a2, 1
    bne s9, a2, fail
    li a2, 0x8000000000000007
    bne s10, a2, fail
    la a2, chain
    bltu s11, a2, fail
    la a2, chain_end
    bgeu s11, a2, fail
    // ---- 2: the same result with and without it
    li t0, 2
    bne s0, a0, fail
    bne s1, a1, fail
    // ---- 3: and the right one
    li t0, 3
    li a2, 0xa3c9e9186a9606fb
    bne a0, a2, fail
    li a2, 0x4922a48cc96d541f
    bne a1, a2, fail

pass:
    li t1, 0x10000000
    sd x0, 0(t1)
1:  j 1b
fail:
    li t1, 0x10000000
    sd t0, 0(t1)
1:  j 1b

    .balign 4
handler:
    sha256sum0 s11, a0            // results the trap must not leave behind
    aes64es t5, a0, a1
    clmul t4, t5, s11
    csrr s10, mcause
    xperm8 t5, t4, t5
    addi s9, s9, 1
    csrr s11, mepc
    mret

chain:
    li a0, 0x0123456789abcdef
    li a1, 0xfedcba9876543210
    li a2, 6
1:
    clz a3, a0
    xor a1, a1, a3
    add a0, a0, a1
    clzw a3, a0
    add a0, a3, a0
    ctz a3, a0
    add a1, a1, a0
    xor a0, a3, a1
    ctzw a3, a0
    xor a1, a1, a3
    add a0, a0, a1
    cpop a3, a0
    add a0, a3, a0
    cpopw a3, a0
    add a1, a1, a0
    xor a0, a3, a1
    clmul a3, a0, a1
    xor a1, a1, a3
    add a0, a0, a1
    clmulh a3, a0, a1
    add a0, a3, a0
    clmulr a3, a0, a1
    add a1, a1, a0
    xor a0, a3, a1
    xperm4 a3, a0, a1
    xor a1, a1, a3
    add a0, a0, a1
    xperm8 a3, a0, a1
    add a0, a3, a0
    aes64es a3, a0, a1
    add a1, a1, a0
    xor a0, a3, a1
    aes64esm a3, a0, a1
    xor a1, a1, a3
    add a0, a0, a1
    aes64ds a3, a0, a1
    add a0, a3, a0
    aes64dsm a3, a0, a1
    add a1, a1, a0
    xor a0, a3, a1
    aes64im a3, a0
    xor a1, a1, a3
    add a0, a0, a1
    aes64ks1i a3, a0, 9
    add a0, a3, a0
    aes64ks2 a3, a0, a1
    add a1, a1, a0
    xor a0, a3, a1
    sha256sig0 a3, a0
    xor a1, a1, a3
    add a0, a0, a1
    sha256sig1 a3, a0
    add a0, a3, a0
    sha256sum0 a3, a0
    add a1, a1, a0
    xor a0, a3, a1
    sha256sum1 a3, a0
    xor a1, a1, a3
    add a0, a0, a1
    sha512sig0 a3, a0
    add a0, a3, a0
    sha512sig1 a3, a0
    add a1, a1, a0
    xor a0, a3, a1
    sha512sum0 a3, a0
    xor a1, a1, a3
    add a0, a0, a1
    sha512sum1 a3, a0
    add a0, a3, a0
    addi a2, a2, -1
    bnez a2, 1b
chain_end:
    ret
