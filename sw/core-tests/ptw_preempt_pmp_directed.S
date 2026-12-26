// A cancelled walk's memory-protection answer must not push out the
// entry that the walk after it is using (F2 Debian crashes, 2026-12-26).
//
// S-mode code ends a page with a load and k NOPs. IF walks for the next
// page; its lower tables lie in 2 MiB blocks that the walker's PMP table
// does not know, so the walker waits for a verdict. The load misses the
// TLB and cancels that walk; its own walk starts at the root, whose block
// is known, and reads at once. The late verdict then takes the oldest
// entry of the PMP table. If that is the root's, the root read comes back
// to an unknown block, which must not count as a denial.
// The load is held back by nothing, a multiply or a divide, so that it
// meets the walk at different steps.
// v data accesses through tables in v other blocks turn the PMP table, so
// every entry is the oldest one in some pass.
// Exit code 0 = pass; otherwise 0x100 | mcause (0x1FF = wrong data),
// plus (variant << 12), (v << 17), (iter << 20).
    .option norvc
    .text
    .globl _start

.equ PT_ROOT, 0x100000
.equ PT_L1,   0x101000       // root[0]: the load's page
.equ PT_L1D,  0x102000       // root[2]: data
.equ PT_L0D,  0x103000
.equ PT_L1W,  0x104000       // root[3]: the turning accesses
.equ BLOCK,   0x200000       // tables below: one per 2 MiB block
.equ PT_L0A,  1*BLOCK        // the load's page
.equ PT_L0B,  2*BLOCK        // the next page
.equ PT_L1B,  3*BLOCK        // root[1]
.equ PT_L0W,  4*BLOCK        // NW of them
.equ NW,      8
.equ VA_B,    0x40000000     // the page before is L1[511][511]
.equ VA_D,    0x80000000
.equ VA_W,    0xC0000000
.equ MAGIC,   0x5a5a1234
.equ NNOP,    8
.equ NVAR,    3*NNOP
.equ NTURN,   6
.equ ITERS,   4

.macro PTE rd, tmp, addr, flags
    li \rd, \addr
    srli \rd, \rd, 2
    ori \rd, \rd, \flags
.endm

_start:
    li t0, 1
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
    // Flags: V1 R2 W4 X8 A64 D128. Pointer = V only.
    li t2, PT_ROOT
    PTE t1, t3, PT_L1, 1
    sd t1, 0(t2)
    PTE t1, t3, PT_L1B, 1
    sd t1, 8(t2)
    PTE t1, t3, PT_L1D, 1
    sd t1, 16(t2)
    PTE t1, t3, PT_L1W, 1
    sd t1, 24(t2)
    li t2, PT_L1 + 511*8
    PTE t1, t3, PT_L0A, 1
    sd t1, 0(t2)
    li t2, PT_L1B
    PTE t1, t3, PT_L0B, 1
    sd t1, 0(t2)
    li t2, PT_L1D
    PTE t1, t3, PT_L0D, 1
    sd t1, 0(t2)
    la t1, page_d
    srli t1, t1, 2
    ori s3, t1, 0xC7              // RW A D
    li t2, PT_L0D
    sd s3, 0(t2)
    li t2, PT_L1W                 // L1W[j] -> the table in block 4 + j
    li t4, PT_L0W
    li t3, NW
2:  srli t1, t4, 2
    ori t1, t1, 1
    sd t1, 0(t2)
    sd s3, 0(t4)
    addi t2, t2, 8
    li t1, BLOCK
    add t4, t4, t1
    addi t3, t3, -1
    bnez t3, 2b
    fence.i
    li t1, 8
    slli t1, t1, 60
    li t2, PT_ROOT >> 12
    or t1, t1, t2
    csrw satp, t1
    li s2, 0                      // iteration
    li s6, 0                      // variant k
    li s7, 0                      // turning accesses v
    li s8, 0                      // next turning table
    li s5, VA_D
    li s9, 1
    j enter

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
    addi s7, s7, 1
    li t2, NTURN
    bltu s7, t2, enter
    li s7, 0
    addi s2, s2, 1
    li t2, ITERS
    bltu s2, t2, enter
    li t1, 0x10000000
    sd x0, 0(t1)
1:  j 1b
m_bad:
    li t1, 0xFF                   // wrong data, no trap
m_fail:
    ori t0, t1, 0x100
    slli t2, s6, 12
    or t0, t0, t2
    slli t2, s7, 17
    or t0, t0, t2
    slli t2, s2, 20
    or t0, t0, t2
    li t1, 0x10000000
    sd t0, 0(t1)
1:  j 1b

enter:
    // This variant's two code pages: the last of L1[2], the first of L1[3].
    la t1, code_pages
    slli t2, s6, 13
    add t1, t1, t2
    srli t1, t1, 2
    ori t1, t1, 0xCB              // RX A D
    li t2, PT_L0A + 511*8
    sd t1, 0(t2)
    addi t1, t1, 0x400
    li t2, PT_L0B
    sd t1, 0(t2)
    sfence.vma                    // cold TLB
    li a0, 0
    li t1, VA_B - 8
    andi t2, s6, NNOP - 1
    slli t2, t2, 2
    sub t1, t1, t2
    csrw mepc, t1
    li t2, (3 << 11)
    csrc mstatus, t2
    li t2, (1 << 11)              // MPP = S
    csrs mstatus, t2
    li t2, (1 << 17)              // MPRV: S-mode data accesses
    csrs mstatus, t2
    lw t3, 0(t1)                  // the load's page into the TLB
    li t4, VA_W
    mv t5, s7
    beqz t5, 4f
3:  slli t1, s8, 21
    add t1, t1, t4
    ld t3, 0(t1)                  // a table in another block
    addi s8, s8, 1
    andi s8, s8, NW - 1
    addi t5, t5, -1
    bnez t5, 3b
4:  csrc mstatus, t2
    mret

    .balign 4096
code_pages:
.altmacro
.macro VARIANT op, k
    .skip 0x1000 - 4*(k + 2)
    op t0, s5, s9                 // t0 = s5
    ld a0, 0(t0)
    .rept k
    nop
    .endr
    ecall
    .skip 0x1000 - 4
.endm
.macro sll0 rd, rs, x
    mv rd, rs
.endm
.macro VARIANTS op
.set i, 0
.rept NNOP
    VARIANT op, %i
    .set i, i + 1
.endr
.endm
    VARIANTS sll0
    VARIANTS mul
    VARIANTS divu

    .balign 4096
page_d:
    .dword MAGIC
    .skip 4096 - 8
