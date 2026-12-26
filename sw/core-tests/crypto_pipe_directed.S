// The instructions of slop_crypto_pipe (#207) in the pipeline: AES, SHA,
// carry-less multiply, xperm and bit counting have their results in MEM
// or in WB. crypto_pipe_tb.cpp checks the results themselves; this file
// checks that the right one reaches every reader, and nobody else.
//   1: every instruction, read 0 to 3 instructions later by ALU, shift,
//      branch, jump, load, store, AMO, CSR, multiply, divide, FP, vector
//      and crypto instructions
//   2: the same with other operands (results from the golden model)
//   3: every instruction around cache misses, vector loads and divides,
//      with operands straight from a load, a multiply and the ALU, and
//      with its result overwritten at once
//   4: not executed behind a taken branch, a mispredicted one, a jump, an
//      mret; exactly once around a trap, whose handler reads the result
//      and uses the unit itself
//   5: a dependent chain takes the same time for any operands
// Code is run twice, the second time from a warm cache.
// Convention: t0 = test number, exit store 0 = pass.
    .option arch, +v

// Each instruction with operands for which it returns 32 (AES64KS1I: 0),
// a result that also serves as address, shift amount and vector length.
.macro OPS_32 m
    \m "clz a3, a1", 0x00000000cfbdc522, 0, 32
    \m "clzw a3, a1", 0xe7f72b2c00000000, 0, 32
    \m "ctz a3, a1", 0xef9fe38300000000, 0, 32
    \m "ctzw a3, a1", 0xec78406b00000000, 0, 32
    \m "cpop a3, a1", 0xc33c5aa50ff0a596, 0, 32
    \m "cpopw a3, a1", 0x49d6b37affffffff, 0, 32
    \m "clmul a3, a1, a2", 0x0000000000000020, 0x0000000000000001, 32
    \m "clmulh a3, a1, a2", 0x0000000000000040, 0x8000000000000000, 32
    \m "clmulr a3, a1, a2", 0x0000000000000020, 0x8000000000000000, 32
    \m "xperm4 a3, a1, a2", 0x0123456789abc2e0, 0x0000000000000020, 32
    \m "xperm8 a3, a1, a2", 0x1122200044556677, 0xff08ff8010ff4005, 32
    \m "aes64es a3, a1, a2", 0x7ed9525252392f54, 0x5252d56e975252e4, 32
    \m "aes64esm a3, a1, a2", 0xa97e4952526bfa9f, 0x0352d42510fe52f7, 32
    \m "aes64ds a3, a1, a2", 0x63ed5363d86863b7, 0x2b63635f6363c9bb, 32
    \m "aes64dsm a3, a1, a2", 0xd09a7163833f6309, 0xe563b78563b7c2f5, 32
    \m "aes64im a3, a1", 0x0000000060202040, 0, 32
    \m "aes64ks1i a3, a1, 0", 0x5252095201234567, 0, 0
    \m "aes64ks2 a3, a1, a2", 0xd3915eb9a0692c47, 0x00000020d3915e99, 32
    \m "sha256sig0 a3, a1", 0x2471af5208fdcc39, 0, 32
    \m "sha256sig1 a3, a1", 0x0756e243c367ff81, 0, 32
    \m "sha256sum0 a3, a1", 0x33f94d8c7a34d1b9, 0, 32
    \m "sha256sum1 a3, a1", 0x313966fd5709ed8d, 0, 32
    \m "sha512sig0 a3, a1", 0x2afe041851e45995, 0, 32
    \m "sha512sig1 a3, a1", 0x001140a015080452, 0, 32
    \m "sha512sum0 a3, a1", 0xbb99177d1bcc48ab, 0, 32
    \m "sha512sum1 a3, a1", 0x12bf6b75079ca4ee, 0, 32
.endm
.macro OPS_ANY m
    \m "clz a3, a1", 0x00000f3d70d6db09, 0, 20
    \m "clzw a3, a1", 0x7826e2e900000ed5, 0, 20
    \m "ctz a3, a1", 0x9dbeb90e4f220000, 0, 17
    \m "ctzw a3, a1", 0x06d7b52e7d900000, 0, 20
    \m "cpop a3, a1", 0xf0a9e55861e43999, 0, 31
    \m "cpopw a3, a1", 0xcdd93406256b9eb4, 0, 17
    \m "clmul a3, a1, a2", 0xe1d829cb4fa8cabb, 0xef2bcd89ac175b52, 0x09fc5d0c8471f506
    \m "clmulh a3, a1, a2", 0xdec1f4705c355216, 0xc583ede5e4b8b3e0, 0x5b1b04a231da0966
    \m "clmulr a3, a1, a2", 0xff714bdd45892ede, 0x6bf396f3d0a5b67c, 0x4d32d895a536baca
    \m "xperm4 a3, a1, a2", 0x2c069d0f2675b2f4, 0x1a4b8b7d183f5cd9, 0xfd59f920ffb27600
    \m "xperm8 a3, a1, a2", 0xa6efd7b26c38f79e, 0x0305ff0106000802, 0x6cd700f7ef9e0038
    \m "aes64es a3, a1, a2", 0x7900d4b97334abf3, 0xb234064c8ab10d4e, 0x8f18d75637c8480d
    \m "aes64esm a3, a1, a2", 0x31b942b0d26e5be2, 0x332bb26087037189, 0x1179076f791c8ee7
    \m "aes64ds a3, a1, a2", 0x7757d5154706fdf2, 0xf02e5972bbf20d82, 0xfec3212f02041504
    \m "aes64dsm a3, a1, a2", 0xad0fe3e33b63c1c9, 0xf77357c72d743e9a, 0x9fcc69dfe3f2151e
    \m "aes64im a3, a1", 0x80b7f1122639460a, 0, 0x4e558c431836dea3
    \m "aes64ks1i a3, a1, 7", 0xbd103a7817e0b775, 0, 0xbc7aca00bc7aca00
    \m "aes64ks2 a3, a1, a2", 0x3dc687d6382d99f6, 0x7159fa85263b83c7, 0x6aa4fe941bfd0411
    \m "sha256sig0 a3, a1", 0xe4d513017fdeae3e, 0, 0xffffffffd88bf76c
    \m "sha256sig1 a3, a1", 0xf8137571c6865ff5, 0, 0xffffffffe435fa04
    \m "sha256sum0 a3, a1", 0x02077012cb9e0990, 0, 0x0000000006479dba
    \m "sha256sum1 a3, a1", 0x9512c71429e03921, 0, 0x00000000509e2c77
    \m "sha512sig0 a3, a1", 0x58baea36ccfa85f8, 0, 0xd4b4ba253d284d72
    \m "sha512sig1 a3, a1", 0xf36cd03e6f5b4d38, 0, 0xf10c2cde1960c918
    \m "sha512sum0 a3, a1", 0x83e08fa851d59ad6, 0, 0x598f60e833f71870
    \m "sha512sum1 a3, a1", 0x71cdb1b978b39eeb, 0, 0x40ab428adf335a3a
.endm

// Readers: rd = f(rs), rs read by the first instruction.
.macro R_add rd, rs
    add \rd, \rs, s7
.endm
.macro R_sub rd, rs
    sub \rd, s7, \rs
.endm
.macro R_addiw rd, rs
    addiw \rd, \rs, 100
.endm
.macro R_sll rd, rs
    sll \rd, s7, \rs
.endm
.macro R_andn rd, rs
    andn \rd, s7, \rs
.endm
.macro R_bne rd, rs
    bne \rs, s3, fail
    li \rd, 1
.endm
.macro R_beq rd, rs
    beq s3, \rs, 1f
    j fail
1:  li \rd, 1
.endm
.macro R_jalr rd, rs
    jalr ra, %lo(pads)(\rs)
    mv \rd, a6
.endm
.macro R_ld rd, rs
    ld \rd, %lo(cells)(\rs)
.endm
.macro R_fld rd, rs
    fld fa0, %lo(cells)(\rs)
    fmv.x.d \rd, fa0
.endm
.macro R_sd_addr rd, rs
    sd s7, %lo(cells)+8(\rs)
    ld \rd, %lo(cells)+8(s3)
    sd x0, %lo(cells)+8(s3)
.endm
.macro R_sd rd, rs
    sd \rs, 0(s1)
    ld \rd, 0(s1)
.endm
.macro R_amo rd, rs
    amoswap.d x0, \rs, (s1)
    ld \rd, 0(s1)
.endm
.macro R_amo_addr rd, rs
    amoor.d \rd, x0, (\rs)
.endm
.macro R_csr rd, rs
    csrw mscratch, \rs
    csrr \rd, mscratch
.endm
.macro R_mul rd, rs
    mul \rd, \rs, s7
.endm
.macro R_mulhu rd, rs
    mulhu \rd, s7, \rs
.endm
.macro R_div rd, rs
    div \rd, s7, \rs
.endm
.macro R_remu rd, rs
    remu \rd, \rs, s7
.endm
.macro R_fmv rd, rs
    fmv.d.x fa0, \rs
    fmv.x.d \rd, fa0
.endm
.macro R_fcvt rd, rs
    fcvt.d.l fa0, \rs
    fmv.x.d \rd, fa0
.endm
.macro R_vmv rd, rs
    vmv.s.x v1, \rs
    vmv.x.s \rd, v1
.endm
.macro R_vadd rd, rs
    vadd.vx v1, v2, \rs
    vmv.x.s \rd, v1
.endm
.macro R_vsetvl rd, rs
    vsetvli \rd, \rs, e8, m1, ta, ma
    vsetivli x0, 4, e64, m1, ta, ma
.endm
.macro R_vle rd, rs
    vle64.v v1, (\rs)
    vmv.x.s \rd, v1
.endm
.macro R_clmul rd, rs
    clmul \rd, \rs, s7
.endm
.macro R_clmulh rd, rs
    clmulh \rd, s7, \rs
.endm
.macro R_aes rd, rs
    aes64esm \rd, \rs, s7
.endm
.macro R_aes_rs2 rd, rs
    aes64ds \rd, s7, \rs
.endm
.macro R_sha rd, rs
    sha512sum0 \rd, \rs
.endm
.macro R_xperm rd, rs
    xperm8 \rd, s7, \rs
.endm
.macro R_cpop rd, rs
    cpop \rd, \rs
.endm

// Other values in every register of the unit and in a3, so that nothing
// left over from the last time can pass for a result.
.macro SCRUB
    aes64ks2 a3, s7, s4
    xperm8 a3, s4, s7
    clmulr a3, s7, s7
    sha512sig0 a3, s4
    li a3, 99
.endm

// \insn writes a3, which \use reads after 0 to 3 other instructions. The
// same reader of s3 (the expected result, written long ago) says what
// must come out.
.macro READ insn, use
    .irp n, 0, 1, 2, 3
    \use a4, s3
    SCRUB
    \insn
    .rept \n
    addi s5, s5, 1
    .endr
    \use a5, a3
    bne a4, a5, fail
    .endr
.endm

.set at, 0                      // each block starts at another fetch offset
.macro BLOCK a, b, r
    .balign 16
    .rept at & 3
    c.nop
    .endr
    .set at, at + 1
    li a1, \a
    li a2, \b
    li s3, \r
    add s10, s3, s7
    li s11, 2
.endm

.macro T_READ insn, a, b, r
    BLOCK \a, \b, \r
.Lread\@:
    .irp use, R_add, R_sub, R_addiw, R_sll, R_andn, R_bne, R_beq, R_jalr, R_ld, \
              R_fld, R_sd_addr, R_sd, R_amo, R_amo_addr, R_csr, R_mul, R_mulhu, \
              R_div, R_remu, R_fmv, R_fcvt, R_vmv, R_vadd, R_vsetvl, R_vle, \
              R_clmul, R_clmulh, R_aes, R_aes_rs2, R_sha, R_xperm, R_cpop
    READ "\insn", \use
    .endr
    addi s11, s11, -1
    bnez s11, .Lread\@
.endm

.macro T_READ_ANY insn, a, b, r
    BLOCK \a, \b, \r
.Lany\@:
    .irp use, R_add, R_sub, R_beq, R_sd, R_csr, R_mul, R_fmv, R_vmv, R_clmulh, R_aes, R_sha
    READ "\insn", \use
    .endr
    addi s11, s11, -1
    bnez s11, .Lany\@
.endm

.macro SUM_IS reg               // a3 + s7, read at once, must be \reg
    add a5, a3, s7
    bne a5, \reg, fail
    SCRUB
.endm
.macro COLD                     // the next address that is not in a cache
    addi s2, s2, 64
.endm

.macro T_STALL insn, a, b, r
    BLOCK \a, \b, \r
    SCRUB
.Lstall\@:
    \insn                       // in WB, in MEM while the load waits
    ld a6, 0(s2)
    SUM_IS s10
    COLD
    \insn
    addi s5, s5, 1
    addi s5, s5, 1
    ld a6, 0(s2)
    SUM_IS s10
    COLD
    ld a6, 0(s2)                // in EX while the load waits
    \insn
    SUM_IS s10
    COLD
    ld a6, 0(s2)
    addi s5, s5, 1
    \insn
    addi s5, s5, 1
    SUM_IS s10
    COLD
    \insn                       // in WB, the next ones behind the load
    ld a6, 0(s2)
    aes64ks2 a4, s7, s7
    sha512sum1 a6, s7
    SUM_IS s10
    COLD
    \insn                       // store data for a line that misses
    sd a3, 0(s2)
    SUM_IS s10
    ld a6, 0(s2)
    bne a6, s3, fail
    sd x0, 0(s2)
    COLD
    \insn
    vle64.v v3, (s1)
    SUM_IS s10
    vle64.v v3, (s1)
    \insn
    SUM_IS s10
    \insn
    divu a6, s7, s4
    SUM_IS s10
    divu a6, s7, s4
    \insn
    SUM_IS s10
    \insn
    fdiv.d fa1, fa2, fa3
    SUM_IS s10

    sd a1, 0(s1)                // operands from loads
    sd a2, 8(s1)
    li a1, 1
    li a2, 2
    ld a1, 0(s1)
    ld a2, 8(s1)
    \insn
    SUM_IS s10
    mul a1, a1, s4              // ... a multiply (s4 = 1) ...
    \insn
    SUM_IS s10
    clmul a2, a2, s4            // ... the unit itself ...
    \insn
    SUM_IS s10
    not a1, a1                  // ... and the ALU
    not a2, a2
    not a1, a1
    not a2, a2
    \insn
    SUM_IS s10

    add a4, s7, 5               // the younger write wins
    \insn
    li a3, 5
    SUM_IS a4
    \insn
    addi s5, s5, 1
    li a3, 5
    SUM_IS a4
    clmul a3, s7, s7
    \insn
    SUM_IS s10
    sha512sum0 a3, s7
    \insn
    SUM_IS s10
    aes64esm a3, s7, s7
    addi s5, s5, 1
    \insn
    SUM_IS s10
    addi s11, s11, -1
    bnez s11, .Lstall\@
.endm

.macro T_KILL insn, a, b, r
    BLOCK \a, \b, \r
    SCRUB
    add a7, s7, 99
.Lkill\@:
    .irp n, 0, 1, 2             // skipped or not, at random
    .rept 3
    andi t1, s6, 1
    srli s6, s6, 1
    neg t2, t1
    and t2, t2, s0
    xor s6, s6, t2
    mv a4, a7
    czero.eqz a4, a4, t1
    czero.nez a6, s10, t1
    or a4, a4, a6
    bnez t1, 1f
    .rept \n
    addi s5, s5, 1
    .endr
    \insn
1:  SUM_IS a4
    .endr
    .endr
    j 1f
    \insn
1:  SUM_IS a7

    la s9, 1f                   // trap in front of it
1:  ld a6, 1(s1)
    \insn
    SUM_IS s10
    bne s8, a7, fail            // (s8: what the handler read)
    \insn                       // trap behind it
    la s9, 1f
    \insn
1:  ld a6, 1(s1)
    SUM_IS s10
    bne s8, s10, fail
    la s9, 1f
    \insn
    addi s5, s5, 1
1:  ecall
    SUM_IS s10
    bne s8, s10, fail
    addi s11, s11, -1
    bnez s11, .Lkill\@
.endm

    .text
    .globl _start
_start:
    j main
    .balign 32
at32:
    .dword 0x5a6b7c8d9eafb0c1, 2, 3, 4
cells:                          // cells + 32 is read as well
    .dword 0x1021324354657687, 0, 0, 0, 0x98a9bacbdcedfe0f, 0, 0, 0
pads:
    li a6, 11
    ret
    .org pads + 32
    li a6, 12
    ret

    .balign 4
handler:
    add t4, a3, s7              // reads the instruction behind which it trapped
    clmulr t5, t4, s7
    aes64dsm t5, t5, t4
    csrr t6, mepc
    bne t6, s9, fail            // no other trap is expected
    addi t6, t6, 4
    csrw mepc, t6
    mv s8, t4
    li s9, 0
    sha512sig1 t5, t5
    mret
    clmul a3, a3, a3            // never executed
    sha512sum0 a3, a3

main:
    la t1, handler
    csrw mtvec, t1
    li t1, (1 << 13) | (1 << 9)
    csrs mstatus, t1            // FP and vector on
    vsetivli x0, 4, e64, m1, ta, ma
    li s7, 0x0506030201070004   // operand of the readers; xperm8 index
    vmv.v.x v2, s7
    fcvt.d.l fa2, s7
    li t1, 3
    fcvt.d.l fa3, t1
    la s1, buf
    li s2, 0x200000
    li s4, 1
    li s6, 0xace1
    li s0, 0xb400
    li s9, 0

    li t0, 1
    OPS_32 T_READ
    li t0, 2
    OPS_ANY T_READ_ANY
    li t0, 3
    OPS_ANY T_STALL
    li t0, 4
    OPS_ANY T_KILL

    // x0 as destination
    clmul x0, s7, s7
    add a5, x0, s7
    bne a5, s7, fail
    sha512sum0 x0, s7
    add a5, x0, s7
    bne a5, s7, fail

    // ---- 5: time. s2: cycles with the first operands.
    li t0, 5
    li s2, 0
    la s3, operands
    li s11, 5
time:
    ld s8, 0(s3)
    ld s9, 8(s3)
    li s10, 3                   // the last run counts: warm cache
    .balign 64
1:  mv a1, s8
    mv a2, s9
    csrr s5, mcycle
    .macro T_CHAIN insn, a, b, r
    \insn
    xor a1, a1, a3
    .endm
    OPS_ANY T_CHAIN
    csrr s6, mcycle
    addi s10, s10, -1
    bnez s10, 1b
    sub s6, s6, s5
    bnez s2, 2f
    mv s2, s6
2:  bne s2, s6, fail
    addi s3, s3, 16
    addi s11, s11, -1
    bnez s11, time

pass:
    li t1, 0x10000000
    sd x0, 0(t1)
1:  j 1b
fail:
    li t1, 0x10000000
    sd t0, 0(t1)
1:  j 1b

    .data
    .balign 64
buf: .dword 0, 0, 0, 0, 0, 0, 0, 0
operands:
    .dword 0, 0, -1, -1, 0x8000000000000000, 1
    .dword 0x0123456789abcdef, 0xfedcba9876543210, 1, 0
