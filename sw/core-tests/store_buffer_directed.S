// Store buffer and look-ahead hits (issue #110). A store that hits is
// parked in the D$'s one-entry buffer and a load in the next cycle has
// already read the arrays, so the load must take the parked lanes:
//   1 every store size/offset against every load size/offset in the same
//     doubleword, back to back, with another store between, and with a
//     gap (expected values computed by the assembler);
//   2 the buffered line evicted by the very next access;
//   3 AMO, LR/SC and a second AMO straight after a store to their word;
//   4 store, FENCE.I, run the stored instruction;
//   5 a load loop with the store of the previous iteration in flight.
// t0 holds the failing case's number (see tb/cpp/core_tb.cpp).
    .option norvc
    .text
    .globl _start
    .set P, 0x1716151413121110
    .set V, 0xa8a7a6a5a4a3a2a1
    .set N, 0

    // mask of 2^\sz bytes
    .macro setmask sym, sz
    .if \sz == 3
    .set \sym, 0xffffffffffffffff
    .else
    .set \sym, (1 << (8 << \sz)) - 1
    .endif
    .endm
    .macro st sz, reg, off, base
    .if \sz == 0
    sb \reg, \off(\base)
    .elseif \sz == 1
    sh \reg, \off(\base)
    .elseif \sz == 2
    sw \reg, \off(\base)
    .else
    sd \reg, \off(\base)
    .endif
    .endm
    .macro ldu sz, reg, off, base
    .if \sz == 0
    lbu \reg, \off(\base)
    .elseif \sz == 1
    lhu \reg, \off(\base)
    .elseif \sz == 2
    lwu \reg, \off(\base)
    .else
    ld \reg, \off(\base)
    .endif
    .endm

    // s0: doubleword under test, s1 = P, s2 = V, s3: another line
    .macro pair ssz, so, lsz, lo
    .set N, N + 1
    setmask SM, \ssz
    setmask LM, \lsz
    .set M, (P & ~(SM << (8 * \so))) | ((V & SM) << (8 * \so))
    .set E, (M >> (8 * \lo)) & LM
    li a1, E
    li t0, N
    sd s1, 0(s0)
    nop
    nop
    st \ssz, s2, \so, s0          // back to back
    ldu \lsz, a0, \lo, s0
    bne a0, a1, fail
    sd s1, 0(s0)
    st \ssz, s2, \so, s0          // another store between
    sd t0, 8(s0)
    ldu \lsz, a0, \lo, s0
    ld a2, 8(s0)
    bne a0, a1, fail
    bne a2, t0, fail
    sd s1, 0(s0)
    ld a2, 0(s3)
    st \ssz, s2, \so, s0          // loads keep the array port busy
    ld a2, 0(s3)
    ld a3, 8(s3)
    ldu \lsz, a0, \lo, s0
    bne a0, a1, fail
    .endm
    .macro loads ssz, so
    .irp o, 0,1,2,3,4,5,6,7
    pair \ssz, \so, 0, \o
    .endr
    .irp o, 0,2,4,6
    pair \ssz, \so, 1, \o
    .endr
    .irp o, 0,4
    pair \ssz, \so, 2, \o
    .endr
    pair \ssz, \so, 3, 0
    .endm

_start:
    la s0, buf
    la s3, buf + 256
    li s1, P
    li s2, V
    loads 0, 0
    loads 0, 1
    loads 0, 2
    loads 0, 3
    loads 0, 4
    loads 0, 5
    loads 0, 6
    loads 0, 7
    loads 1, 0
    loads 1, 2
    loads 1, 4
    loads 1, 6
    loads 2, 0
    loads 2, 4
    loads 3, 0

    // 2: eviction with the store still buffered. Eight lines of one
    // set (4 KiB apart) in a 4-way cache, each stored then followed at
    // once by a miss on the next.
    li t0, 0x7001
    la s4, big
    li s5, 0x1000
    li a4, 64                    // 8 lines x 8 rounds
    mv a5, x0
1:  andi a6, a5, 7
    mul a6, a6, s5
    add a6, a6, s4
    addi a0, a5, 100
    sd a0, 0(a6)                 // hit or miss, then buffered
    sw a5, 12(a6)
    xor a7, a6, s5               // the neighbour line, same set
    ld a1, 0(a7)
    ld a2, 0(a6)
    bne a2, a0, fail
    lw a2, 12(a6)
    bne a2, a5, fail
    addi a5, a5, 1
    blt a5, a4, 1b
    li t0, 0x7002                // what the last round left behind
    li a5, 56
1:  andi a6, a5, 7
    mul a6, a6, s5
    add a6, a6, s4
    addi a0, a5, 100
    ld a2, 0(a6)
    bne a2, a0, fail
    addi a5, a5, 1
    blt a5, a4, 1b

    // 3: AMO / LR / SC straight after a store to the same word
    li t0, 0x7003
    li a0, 5
    li a1, 7
    li a3, 12
    sd a0, 0(s0)
    amoadd.d a2, a1, (s0)
    bne a2, a0, fail
    ld a2, 0(s0)
    bne a2, a3, fail
    li t0, 0x7004
    sw a1, 4(s0)
    addi a4, s0, 4
    amoswap.w a2, a0, (a4)
    amoadd.w a5, a0, (a4)        // back-to-back AMOs
    bne a2, a1, fail
    bne a5, a0, fail
    lw a2, 4(s0)
    li a3, 10
    bne a2, a3, fail
    li t0, 0x7005
    sd a1, 0(s0)
    lr.d a2, (s0)
    sc.d a5, a0, (s0)
    ld a3, 0(s0)
    bne a2, a1, fail
    bnez a5, fail
    bne a3, a0, fail
    li t0, 0x7006                // the store between kills the SC
    lr.d a2, (s0)
    sb a1, 3(s0)
    sc.d a5, a1, (s0)
    ld a3, 0(s0)
    li a4, 0x07000005
    beqz a5, fail
    bne a3, a4, fail

    // 4: store an instruction, FENCE.I, run it (twice: the second
    // store hits a line the clean just left clean)
    li t0, 0x7007
    la a4, patch
    li a1, 0x02a00513            // addi a0, x0, 42
    sw a1, 0(a4)
    fence.i
    jal ra, patch
    li a2, 42
    bne a0, a2, fail
    li a1, 0x02b00513            // addi a0, x0, 43
    sw a1, 0(a4)
    fence.i
    jal ra, patch
    li a2, 43
    bne a0, a2, fail

    // 5: prefix sum in place: each load is the last iteration's store
    li t0, 0x7008
    li a4, 64
    mv a5, s0
    li a3, 1
1:  sd a3, 0(a5)
    addi a5, a5, 8
    addi a4, a4, -1
    bnez a4, 1b
    li a4, 63
    mv a5, s0
1:  ld a0, 0(a5)
    ld a1, 8(a5)
    add a0, a0, a1
    sd a0, 8(a5)
    addi a5, a5, 8
    addi a4, a4, -1
    bnez a4, 1b
    ld a0, 0(a5)
    li a1, 64
    bne a0, a1, fail

pass:
    li t1, 0x10000000
    sd x0, 0(t1)
1:  j 1b
fail:
    li t1, 0x10000000
    sd t0, 0(t1)
1:  j 1b

    .align 6
patch:
    nop
    ret

    .data
    .align 6
buf: .zero 1024
    .align 12
big: .zero 0x8000
