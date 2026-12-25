/* Slopcore SDK runtime: UART console, printf-lite, pass/fail/exit, trap
 * dispatch, delays, bump allocator and the small libc subset the
 * compiler may call. See include/slop.h for the API. */
#include <stdarg.h>

#include "slop.h"

#ifndef SLOP_PROG
#define SLOP_PROG "program"
#endif

/* Keep the libc subset scalar: GCC would otherwise vectorize these
 * loops (or turn them back into calls to themselves). */
#define SLOP_SCALAR __attribute__((optimize("no-tree-vectorize", "no-tree-loop-distribute-patterns")))

/* ---------------- console ---------------- */
void slop_putc(char c) {
  if (c == '\n') slop_putc('\r');
  while ((SLOP_REG8(SLOP_UART_BASE + SLOP_UART_LSR) & SLOP_UART_LSR_THRE) == 0) {
  }
  SLOP_REG8(SLOP_UART_BASE + SLOP_UART_THR) = (uint8_t)c;
}

void slop_puts(const char *s) {
  while (*s) slop_putc(*s++);
}

int slop_getc(void) {
  if ((SLOP_REG8(SLOP_UART_BASE + SLOP_UART_LSR) & SLOP_UART_LSR_DR) == 0) return -1;
  return SLOP_REG8(SLOP_UART_BASE + SLOP_UART_RBR);
}

/* Emits one formatted number; returns characters written. */
static int put_num(uint64_t v, int base, int upper, int neg, int width,
                   int zero, int left) {
  char buf[24];
  const char *digits = upper ? "0123456789ABCDEF" : "0123456789abcdef";
  int n = 0, out = 0;
  do {
    buf[n++] = digits[v % (uint64_t)base];
    v /= (uint64_t)base;
  } while (v != 0);
  int len = n + (neg ? 1 : 0);
  if (neg && zero) {
    slop_putc('-');
    out++;
  }
  if (!left) {
    for (; len < width; len++, out++) slop_putc(zero ? '0' : ' ');
  }
  if (neg && !zero) {
    slop_putc('-');
    out++;
  }
  while (n > 0) {
    slop_putc(buf[--n]);
    out++;
  }
  if (left) {
    for (; len < width; len++, out++) slop_putc(' ');
  }
  return out;
}

int slop_printf(const char *fmt, ...) {
  va_list ap;
  int out = 0;
  va_start(ap, fmt);
  for (; *fmt; fmt++) {
    if (*fmt != '%') {
      slop_putc(*fmt);
      out++;
      continue;
    }
    fmt++;
    int zero = 0, left = 0, width = 0, lng = 0;
    for (;; fmt++) {
      if (*fmt == '0') {
        zero = 1;
      } else if (*fmt == '-') {
        left = 1;
      } else {
        break;
      }
    }
    if (left) zero = 0;
    while (*fmt >= '0' && *fmt <= '9') width = width * 10 + (*fmt++ - '0');
    while (*fmt == 'l' || *fmt == 'z') {
      lng++;
      fmt++;
    }
    switch (*fmt) {
      case 'c':
        slop_putc((char)va_arg(ap, int));
        out++;
        break;
      case 's': {
        const char *s = va_arg(ap, const char *);
        int len = 0;
        if (s == NULL) s = "(null)";
        while (s[len]) len++;
        if (!left) {
          for (; len < width; width--, out++) slop_putc(' ');
        }
        for (const char *p = s; *p; p++, out++) slop_putc(*p);
        if (left) {
          for (; len < width; width--, out++) slop_putc(' ');
        }
        break;
      }
      case 'd':
      case 'i': {
        int64_t v = lng ? va_arg(ap, int64_t) : va_arg(ap, int);
        uint64_t mag = v < 0 ? (uint64_t)0 - (uint64_t)v : (uint64_t)v;
        out += put_num(mag, 10, 0, v < 0, width, zero, left);
        break;
      }
      case 'u':
      case 'x':
      case 'X': {
        uint64_t v = lng ? va_arg(ap, uint64_t) : va_arg(ap, unsigned);
        out += put_num(v, *fmt == 'u' ? 10 : 16, *fmt == 'X', 0, width, zero, left);
        break;
      }
      case 'p':
        slop_puts("0x");
        out += 2 + put_num((uint64_t)(uintptr_t)va_arg(ap, void *), 16, 0, 0,
                           16, 1, 0);
        break;
      case '%':
        slop_putc('%');
        out++;
        break;
      case '\0':
        fmt--; /* lone '%' at the end */
        break;
      default: /* unsupported: print it verbatim */
        slop_putc('%');
        slop_putc(*fmt);
        out += 2;
        break;
    }
  }
  va_end(ap);
  return out;
}

void slop_print_fixed(double x, int decimals) {
  if (x < 0) {
    slop_putc('-');
    x = -x;
  }
  double scale = 1.0;
  for (int i = 0; i < decimals; i++) scale *= 10.0;
  uint64_t scaled = (uint64_t)(x * scale + 0.5); /* round half up */
  uint64_t ip = scaled, fp = 0, s = 1;
  for (int i = 0; i < decimals; i++) s *= 10;
  ip = scaled / s;
  fp = scaled % s;
  slop_printf("%lu", (unsigned long)ip);
  if (decimals > 0) {
    slop_putc('.');
    put_num(fp, 10, 0, 0, decimals, 1, 0);
  }
}

void slop_print_hex(const void *buf, size_t n) {
  const uint8_t *p = (const uint8_t *)buf;
  for (size_t i = 0; i < n; i++) slop_printf("%02x", p[i]);
}

/* ---------------- pass / fail / exit ---------------- */
static const char *test_name = SLOP_PROG;

void slop_set_test_name(const char *name) { test_name = name; }
const char *slop_test_name(void) { return test_name; }

void slop_halt(void) {
  slop_irq_global_disable();
  for (;;) slop_wfi();
}

void slop_pass(void) {
  slop_printf("SLOP TEST PASS %s\n", test_name);
  slop_halt();
}

/* The reason is printed on its own line first as well: the F2 host
 * runtime stops reading at the fail marker itself. */
void slop_fail(const char *why) {
  if (why == NULL) why = "";
  slop_printf("error: %s\n", why);
  slop_printf("SLOP TEST FAIL %s: %s\n", test_name, why);
  slop_halt();
}

void slop_exit(int code) {
  if (code == 0) slop_pass();
  slop_printf("error: exit code %d\n", code);
  slop_printf("SLOP TEST FAIL %s: exit code %d\n", test_name, code);
  slop_halt();
}

void slop_check_failed(const char *expr, const char *file, int line) {
  slop_printf("check failed at %s:%d: %s\n", file, line, expr);
  slop_fail("SLOP_CHECK");
}

/* ---------------- traps ---------------- */
static slop_irq_handler_t irq_handler;
static slop_exc_handler_t exc_handler;

void slop_set_irq_handler(slop_irq_handler_t fn) { irq_handler = fn; }
void slop_set_exc_handler(slop_exc_handler_t fn) { exc_handler = fn; }

static const char *exc_name(uint64_t cause) {
  static const char *const names[] = {
      "instruction address misaligned", "instruction access fault",
      "illegal instruction", "breakpoint", "load address misaligned",
      "load access fault", "store/AMO address misaligned",
      "store/AMO access fault", "ecall from U-mode", "ecall from S-mode",
      "reserved", "ecall from M-mode", "instruction page fault",
      "load page fault", "reserved", "store/AMO page fault"};
  return cause < 16 ? names[cause] : "unknown";
}

/* Called by slop_trap_entry (crt0.S) with the saved register frame;
 * returns the PC to resume at. */
uint64_t slop_trap_dispatch(uint64_t *frame) {
  (void)frame;
  uint64_t mcause = slop_csr_read(mcause);
  uint64_t mepc = slop_csr_read(mepc);
  if (mcause & SLOP_MCAUSE_IRQ) {
    uint64_t irq = mcause & ~SLOP_MCAUSE_IRQ;
    if (irq_handler != NULL) {
      irq_handler(irq);
      return mepc;
    }
    slop_printf("SLOP TRAP unexpected interrupt %lu (no handler)\n",
                 (unsigned long)irq);
    slop_fail("unexpected interrupt");
  }
  uint64_t mtval = slop_csr_read(mtval);
  if (exc_handler != NULL) {
    uint64_t resume = exc_handler(mcause, mepc, mtval);
    if (resume != 0) return resume;
  }
  slop_printf("SLOP TRAP mcause=0x%lx (%s) mepc=0x%lx mtval=0x%lx\n",
               (unsigned long)mcause, exc_name(mcause), (unsigned long)mepc,
               (unsigned long)mtval);
  slop_fail("unhandled exception");
}

/* ---------------- misc ---------------- */
void slop_delay_cycles(uint64_t n) {
  uint64_t t0 = slop_rdcycle();
  while (slop_rdcycle() - t0 < n) {
  }
}

/* Performance-harness regions (slop_perf_begin / slop_perf_end). */
slop_perf_t slop_perf_start_;

slop_perf_t slop_perf_report_(unsigned id, slop_perf_t t) {
  slop_printf("SLOP PERF region=%u cycles=%llu instret=%llu\n", id,
               (unsigned long long)t.cycles, (unsigned long long)t.instret);
  return t;
}

extern char _end[], _ram_end[];
static uintptr_t heap_next;

void *slop_alloc(size_t n, size_t align) {
  if (heap_next == 0) heap_next = (uintptr_t)_end;
  if (align == 0) align = 16;
  uintptr_t p = (heap_next + align - 1) & ~(uintptr_t)(align - 1);
  if (p + n > (uintptr_t)_ram_end || p + n < p) return NULL;
  heap_next = p + n;
  return (void *)p;
}

/* ---------------- libc subset ---------------- */
SLOP_SCALAR void *memset(void *dst, int c, size_t n) {
  uint8_t *d = (uint8_t *)dst;
  if ((((uintptr_t)d) & 7) == 0) {
    uint64_t w = (uint8_t)c;
    w |= w << 8;
    w |= w << 16;
    w |= w << 32;
    for (; n >= 8; n -= 8, d += 8) *(uint64_t *)d = w;
  }
  while (n--) *d++ = (uint8_t)c;
  return dst;
}

SLOP_SCALAR void *memcpy(void *dst, const void *src, size_t n) {
  uint8_t *d = (uint8_t *)dst;
  const uint8_t *s = (const uint8_t *)src;
  if (((((uintptr_t)d) | ((uintptr_t)s)) & 7) == 0) {
    for (; n >= 8; n -= 8, d += 8, s += 8) *(uint64_t *)d = *(const uint64_t *)s;
  }
  while (n--) *d++ = *s++;
  return dst;
}

SLOP_SCALAR void *memmove(void *dst, const void *src, size_t n) {
  uint8_t *d = (uint8_t *)dst;
  const uint8_t *s = (const uint8_t *)src;
  if (d <= s || d >= s + n) return memcpy(dst, src, n);
  while (n--) d[n] = s[n];
  return dst;
}

SLOP_SCALAR int memcmp(const void *a, const void *b, size_t n) {
  const uint8_t *x = (const uint8_t *)a, *y = (const uint8_t *)b;
  for (size_t i = 0; i < n; i++) {
    if (x[i] != y[i]) return x[i] < y[i] ? -1 : 1;
  }
  return 0;
}

SLOP_SCALAR size_t strlen(const char *s) {
  size_t n = 0;
  while (s[n]) n++;
  return n;
}

SLOP_SCALAR int strcmp(const char *a, const char *b) {
  while (*a && *a == *b) {
    a++;
    b++;
  }
  return (int)(uint8_t)*a - (int)(uint8_t)*b;
}
