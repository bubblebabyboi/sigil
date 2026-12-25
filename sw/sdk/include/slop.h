/* Slopcore bare-metal SDK: the one header a program includes.
 *
 * Programs run in M-mode, alone on the hart, linked at 0x8000_0000
 * (sw/sdk/link.ld). The startup code (sw/sdk/lib/crt0.S) sets up the
 * stack and gp, clears .bss, turns on the FPU and vector unit
 * (mstatus.FS/VS), installs a trap vector, calls main() and passes its
 * return value to slop_exit(). Guide: docs/PROGRAMMING.md.
 *
 * Contents:
 *   memory map (docs/SPEC.md section 4) and MMIO helpers
 *   UART console: slop_putc / slop_puts / slop_printf (printf-lite)
 *   pass/fail convention: SLOP TEST PASS <name> / SLOP TEST FAIL <name>
 *   CSR, performance counter, CLINT timer and interrupt helpers
 *   crypto/hash accelerator driver (register map: sw/slop_crypto.h)
 *
 * Reference code, NOT constant-time: do not handle private keys with
 * it (docs/SPEC.md section 3, security note). */
#ifndef SLOP_H
#define SLOP_H

#include <stddef.h>
#include <stdint.h>

#include "slop_crypto.h" /* sw/slop_crypto.h: accelerator register map */

#ifdef __cplusplus
extern "C" {
#endif

/* ------------------------------------------------------------------ */
/* Memory map (slop_soc_top, sw/linux/slop.dts)                      */
/* ------------------------------------------------------------------ */
#define SLOP_BOOTROM_BASE 0x00001000UL /* 4 KiB; jumps to 0x8000_0000 */
#define SLOP_CLINT_BASE   0x02000000UL
#define SLOP_PLIC_BASE    0x0C000000UL
#define SLOP_UART_BASE    0x10000000UL /* 16550, byte registers */
/* SLOP_CRYPTO_BASE 0x2000_0000 comes from slop_crypto.h. */
#define SLOP_RAM_BASE     0x80000000UL
#define SLOP_RAM_SIZE     0x08000000UL /* 128 MiB (sim and F2) */

/* CLINT registers (one mtime tick per core clock cycle). */
#define SLOP_CLINT_MSIP     (SLOP_CLINT_BASE + 0x0000)
#define SLOP_CLINT_MTIMECMP (SLOP_CLINT_BASE + 0x4000)
#define SLOP_CLINT_MTIME    (SLOP_CLINT_BASE + 0xBFF8)

/* 16550 UART registers (byte offsets). */
#define SLOP_UART_THR 0 /* write: transmit byte   */
#define SLOP_UART_RBR 0 /* read: received byte    */
#define SLOP_UART_IER 1
#define SLOP_UART_LSR 5
#define SLOP_UART_LSR_DR   0x01 /* receive data ready */
#define SLOP_UART_LSR_THRE 0x20 /* transmitter can take a byte */

/* MMIO accessors. Devices are uncached (only RAM is cacheable). */
#define SLOP_REG8(a)  (*(volatile uint8_t *)(uintptr_t)(a))
#define SLOP_REG32(a) (*(volatile uint32_t *)(uintptr_t)(a))
#define SLOP_REG64(a) (*(volatile uint64_t *)(uintptr_t)(a))

/* ------------------------------------------------------------------ */
/* Console (UART)                                                      */
/* ------------------------------------------------------------------ */
void slop_putc(char c); /* '\n' is sent as "\r\n" */
void slop_puts(const char *s); /* no newline appended */
/* Returns the next received byte, or -1 if none is waiting. */
int slop_getc(void);
/* printf-lite: %c %s %d %i %u %x %X %p %%, length modifiers l / ll / z,
 * flags '0' and '-', field width (e.g. %08x, %-10s, %16llx). No
 * floating point: print doubles with slop_print_fixed(). Returns the
 * number of characters written. */
int slop_printf(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
/* Prints x with `decimals` digits after the point (|x| < 2^63). */
void slop_print_fixed(double x, int decimals);
/* Prints n bytes as lowercase hex (no separators). */
void slop_print_hex(const void *buf, size_t n);

/* ------------------------------------------------------------------ */
/* Pass/fail convention                                                */
/* ------------------------------------------------------------------ */
/* The test name defaults to the program name (PROG in the Makefile).
 * slop_pass() prints "SLOP TEST PASS <name>" and halts;
 * slop_fail() prints "SLOP TEST FAIL <name>: <why>" and halts.
 * Returning from main() calls slop_exit(ret): 0 = pass, else fail.
 * soc_rtl_tb / fpga_top_tb (--exit-string / --fail-string) and the F2
 * host runtime (slop_host --exit / --fail) end the run on these. */
void slop_set_test_name(const char *name);
const char *slop_test_name(void);
__attribute__((noreturn)) void slop_pass(void);
__attribute__((noreturn)) void slop_fail(const char *why);
__attribute__((noreturn)) void slop_exit(int code);
/* Halt the hart: interrupts off, wfi forever. */
__attribute__((noreturn)) void slop_halt(void);

/* Fails the test with file:line and the expression text if !cond. */
#define SLOP_CHECK(cond)                                         \
  do {                                                            \
    if (!(cond)) slop_check_failed(#cond, __FILE__, __LINE__);   \
  } while (0)
__attribute__((noreturn)) void slop_check_failed(const char *expr,
                                                  const char *file, int line);

/* ------------------------------------------------------------------ */
/* CSRs, counters                                                      */
/* ------------------------------------------------------------------ */
#define SLOP_STR_(x) #x
#define SLOP_STR(x) SLOP_STR_(x)
#define slop_csr_read(csr)                                   \
  ({                                                          \
    uint64_t v_;                                              \
    __asm__ volatile("csrr %0, " SLOP_STR(csr) : "=r"(v_)); \
    v_;                                                       \
  })
#define slop_csr_write(csr, val) \
  __asm__ volatile("csrw " SLOP_STR(csr) ", %0" ::"rK"((uint64_t)(val)) : "memory")
#define slop_csr_set(csr, bits) \
  __asm__ volatile("csrs " SLOP_STR(csr) ", %0" ::"rK"((uint64_t)(bits)) : "memory")
#define slop_csr_clear(csr, bits) \
  __asm__ volatile("csrc " SLOP_STR(csr) ", %0" ::"rK"((uint64_t)(bits)) : "memory")

/* The counter reads and the perf-region markers below are always
 * inlined, also under -fno-inline (Dhrystone's ground rules), so a
 * measured region has no call overhead at its edges. */
#define SLOP_ALWAYS_INLINE static inline __attribute__((always_inline))

/* Core clock cycles / retired instructions since reset (64-bit). */
SLOP_ALWAYS_INLINE uint64_t slop_rdcycle(void) {
  uint64_t v;
  __asm__ volatile("rdcycle %0" : "=r"(v));
  return v;
}
SLOP_ALWAYS_INLINE uint64_t slop_rdinstret(void) {
  uint64_t v;
  __asm__ volatile("rdinstret %0" : "=r"(v));
  return v;
}
/* time CSR = CLINT mtime (one tick per core clock). */
static inline uint64_t slop_rdtime(void) {
  uint64_t v;
  __asm__ volatile("rdtime %0" : "=r"(v));
  return v;
}

/* Cycle + instret snapshot for measuring a code region. */
typedef struct {
  uint64_t cycles, instret;
} slop_perf_t;
SLOP_ALWAYS_INLINE slop_perf_t slop_perf_now(void) {
  slop_perf_t p;
  p.cycles = slop_rdcycle();
  p.instret = slop_rdinstret();
  return p;
}
SLOP_ALWAYS_INLINE slop_perf_t slop_perf_since(slop_perf_t start) {
  slop_perf_t p = slop_perf_now();
  p.cycles -= start.cycles;
  p.instret -= start.instret;
  return p;
}

/* Measured region for the performance harness (make -C sim perf,
 * docs/PERFORMANCE.md):
 *   slop_perf_begin();  work();  slop_perf_t t = slop_perf_end();
 * slop_perf_begin() writes the begin marker, then snapshots
 * mcycle/minstret; slop_perf_end() snapshots them, writes the end
 * marker, prints "SLOP PERF region=<id> cycles=<n> instret=<n>" and
 * returns the delta. A marker is one write to mhpmevent31, which this
 * core ignores (no architectural effect, no pipeline flush). In
 * simulation the event counters in slop_cpu count every cycle between
 * the two markers and write a SLOP_PERF record; on hardware only the
 * mcycle/minstret numbers exist. One region is open at a time; the
 * _id forms tag it (0..255) when a program measures several. */
#define SLOP_PERF_MARK_CSR mhpmevent31
#define SLOP_PERF_MAGIC 0x50450000UL /* marker[63:16] = "PE" */
extern slop_perf_t slop_perf_start_;
SLOP_ALWAYS_INLINE void slop_perf_mark_(uint64_t v) {
  __asm__ volatile("csrw " SLOP_STR(SLOP_PERF_MARK_CSR) ", %0" ::"r"(v)
                   : "memory");
}
SLOP_ALWAYS_INLINE void slop_perf_begin_id(unsigned id) {
  slop_perf_mark_(SLOP_PERF_MAGIC | ((uint64_t)(id & 0xffu) << 8) | 1u);
  slop_perf_start_ = slop_perf_now();
}
slop_perf_t slop_perf_report_(unsigned id, slop_perf_t t);
SLOP_ALWAYS_INLINE slop_perf_t slop_perf_end_id(unsigned id) {
  slop_perf_t t = slop_perf_since(slop_perf_start_);
  slop_perf_mark_(SLOP_PERF_MAGIC | ((uint64_t)(id & 0xffu) << 8) | 2u);
  return slop_perf_report_(id, t);
}
SLOP_ALWAYS_INLINE void slop_perf_begin(void) { slop_perf_begin_id(0); }
SLOP_ALWAYS_INLINE slop_perf_t slop_perf_end(void) { return slop_perf_end_id(0); }

static inline void slop_fence(void) { __asm__ volatile("fence" ::: "memory"); }
/* Required after writing instructions to memory (D$ write-back +
 * I$ invalidate), before executing them. */
static inline void slop_fence_i(void) { __asm__ volatile("fence.i" ::: "memory"); }
static inline void slop_wfi(void) { __asm__ volatile("wfi"); }

/* Busy-wait (in core clock cycles). */
void slop_delay_cycles(uint64_t n);

/* ------------------------------------------------------------------ */
/* CLINT timer and interrupts                                          */
/* ------------------------------------------------------------------ */
#define SLOP_MSTATUS_MIE (1UL << 3)
#define SLOP_MIE_MSIE (1UL << 3)
#define SLOP_MIE_MTIE (1UL << 7)
#define SLOP_MIE_MEIE (1UL << 11)
#define SLOP_MCAUSE_IRQ (1UL << 63)
#define SLOP_IRQ_M_SOFT 3
#define SLOP_IRQ_M_TIMER 7
#define SLOP_IRQ_M_EXT 11

static inline uint64_t slop_mtime(void) { return SLOP_REG64(SLOP_CLINT_MTIME); }
static inline void slop_set_mtimecmp(uint64_t t) { SLOP_REG64(SLOP_CLINT_MTIMECMP) = t; }
static inline uint64_t slop_get_mtimecmp(void) { return SLOP_REG64(SLOP_CLINT_MTIMECMP); }
/* mtimecmp = mtime + ticks. */
static inline void slop_timer_after(uint64_t ticks) { slop_set_mtimecmp(slop_mtime() + ticks); }
/* mtimecmp = all ones: the timer interrupt is never pending. */
static inline void slop_timer_off(void) { slop_set_mtimecmp(~0ULL); }

static inline void slop_irq_global_enable(void) { slop_csr_set(mstatus, SLOP_MSTATUS_MIE); }
static inline void slop_irq_global_disable(void) { slop_csr_clear(mstatus, SLOP_MSTATUS_MIE); }
static inline void slop_irq_enable(uint64_t mie_bits) { slop_csr_set(mie, mie_bits); }
static inline void slop_irq_disable(uint64_t mie_bits) { slop_csr_clear(mie, mie_bits); }

/* Interrupt handler: called from the trap vector with the interrupt
 * number (mcause without bit 63). It must clear the source (e.g. move
 * mtimecmp) before returning, or the interrupt is taken again. The
 * trap vector saves the integer and caller-saved FP registers; handlers
 * must not use vector instructions (vector state is not saved). */
typedef void (*slop_irq_handler_t)(uint64_t irq);
void slop_set_irq_handler(slop_irq_handler_t fn);

/* Synchronous exceptions (illegal instruction, misaligned or faulting
 * access, ecall, ...) print "SLOP TRAP mcause=.. mepc=.. mtval=.."
 * and fail the test. A program can take them instead: the handler
 * gets mcause/mepc/mtval and returns the PC to resume at, or 0 to
 * fall back to the default (fail). */
typedef uint64_t (*slop_exc_handler_t)(uint64_t mcause, uint64_t mepc,
                                         uint64_t mtval);
void slop_set_exc_handler(slop_exc_handler_t fn);
/* PC of the instruction after the one at `pc` (2 or 4 bytes: the
 * program is built with C, so an instruction may be compressed). Use it
 * to return past a faulting instruction from an exception handler. */
static inline uint64_t slop_next_pc(uint64_t pc) {
  return pc + (((*(volatile uint16_t *)(uintptr_t)pc) & 3) == 3 ? 4 : 2);
}

/* ------------------------------------------------------------------ */
/* Bump allocator over the RAM after the stack (no free).               */
/* ------------------------------------------------------------------ */
void *slop_alloc(size_t n, size_t align); /* NULL when out of RAM */

/* libc subset provided by the SDK (the compiler may call these). */
void *memset(void *dst, int c, size_t n);
void *memcpy(void *dst, const void *src, size_t n);
void *memmove(void *dst, const void *src, size_t n);
int memcmp(const void *a, const void *b, size_t n);
size_t strlen(const char *s);
int strcmp(const char *a, const char *b);

/* ------------------------------------------------------------------ */
/* Crypto accelerator (0x2000_0000, docs/SPEC.md section 3)            */
/* ------------------------------------------------------------------ */

/* SHA-256 engine: one 512-bit block per start, from the IV, no
 * chaining. slop_sha256() pads in software, so it hashes messages of
 * up to 55 bytes (one block). Returns 0, or -1 if len > 55 (hash longer
 * messages in software, or use SHA-512 / SHA3 on the streaming engine).
 * The digest is in standard byte order. */
#define SLOP_SHA256_MAX_LEN 55
int slop_sha256(const void *msg, size_t len, uint8_t digest[32]);
/* Raw block interface: 16 big-endian message words in, the 8 digest
 * words H0..H7 out (no padding added). */
void slop_sha256_block(const uint32_t block[16], uint32_t h[8]);

/* Streaming hash engine: arbitrary-length messages, padding in
 * hardware. mode: SLOP_HASH_SHA512 (64-byte digest), SLOP_HASH_SHA3_256,
 * SLOP_HASH_KECCAK256 (32 bytes), SLOP_HASH_SHAKE256 (any length).
 * One message at a time (the engine is a single instance):
 *   slop_hash_init(mode); slop_hash_update(p, n)...; slop_hash_final(out, len)
 * or the one-shot slop_hash(). Returns 0, or -1 if the engine flagged
 * a protocol error (HSTATUS.err) or outlen is too long for the mode. */
void slop_hash_init(int mode);
void slop_hash_update(const void *data, size_t len);
int slop_hash_final(uint8_t *out, size_t outlen);
int slop_hash(int mode, const void *msg, size_t len, uint8_t *out,
               size_t outlen);

/* 256-bit field unit: add/sub/mul mod p with p selected by MODSEL. */
typedef struct {
  uint64_t v[4]; /* little-endian 64-bit limbs */
} slop_fe_t;
#define SLOP_MOD_SECP256K1 0 /* p = 2^256 - 2^32 - 977 */
#define SLOP_MOD_CURVE25519 1 /* p = 2^255 - 19 */
#define SLOP_MOD_CUSTOM 2 /* slop_fe_set_modulus() */
void slop_fe_modsel(uint32_t sel);
void slop_fe_set_modulus(const slop_fe_t *m); /* also selects CUSTOM */
void slop_fe_add(const slop_fe_t *a, const slop_fe_t *b, slop_fe_t *r);
void slop_fe_sub(const slop_fe_t *a, const slop_fe_t *b, slop_fe_t *r);
void slop_fe_mul(const slop_fe_t *a, const slop_fe_t *b, slop_fe_t *r);
void slop_fe_pow(const slop_fe_t *a, const slop_fe_t *e, slop_fe_t *r);
static inline void slop_fe_set_u64(slop_fe_t *r, uint64_t x) {
  r->v[0] = x;
  r->v[1] = r->v[2] = r->v[3] = 0;
}
static inline int slop_fe_eq(const slop_fe_t *a, const slop_fe_t *b) {
  return ((a->v[0] ^ b->v[0]) | (a->v[1] ^ b->v[1]) | (a->v[2] ^ b->v[2]) |
          (a->v[3] ^ b->v[3])) == 0;
}

/* Ed25519 signature verify (RFC 8032 section 5.1.7, cofactorless as in
 * sw/ec_ops.py): Curve25519 field ops on the accelerator, k =
 * SHA-512(R || A || M) on the streaming hash engine. Leaves MODSEL set
 * to Curve25519. Returns SLOP_ED25519_OK (0) or the reason for
 * rejection. Variable-time: fine for public inputs only. */
#define SLOP_ED25519_OK 0
#define SLOP_ED25519_BAD_KEY 1 /* A does not decode to a curve point */
#define SLOP_ED25519_BAD_S 2 /* S >= L (non-canonical) */
#define SLOP_ED25519_MISMATCH 3 /* [S]B - [k]A != R */
int slop_ed25519_verify(const uint8_t pub[32], const void *msg, size_t len,
                         const uint8_t sig[64]);

#ifdef __cplusplus
}
#endif
#endif /* SLOP_H */
