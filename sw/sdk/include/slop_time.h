/* Time a block of C or C++ code with the core's hardware timer (#115).
 * The same header works on bare metal (with slop.h) and on Linux.
 *
 *   SLOP_TIME_BLOCK("sha256") { sha256(msg, len, out); }
 *   // sha256: 12,340 ns (1,234 cycles)
 *
 *   SLOP_TIME_REPEAT("sha256", 20) { sha256(msg, len, out); }
 *   // sha256: min 12,340 ns, median 12,350 ns, max 12,900 ns (20 runs)
 *
 *   slop_timer_t t = slop_timer_start();
 *   work();
 *   slop_time_t r = slop_timer_stop(t);   // r.ns, r.cycles, r.interrupts
 *
 * The timer counts core clock cycles. A read takes effect after all
 * earlier instructions and always costs the same, so that cost is
 * subtracted: an empty block takes 0 cycles. Timers may nest or overlap.
 * r.interrupts and r.traps say how often the block was interrupted or
 * trapped (page faults, system calls): such a run includes foreign work
 * and is worth repeating.
 *
 * The compiler may move plain arithmetic across a timer read if nothing
 * ties it to memory. Pass results that are otherwise unused, or computed
 * just before the block, through SLOP_KEEP(x).
 * Do not leave SLOP_TIME_BLOCK with break, goto or return: nothing is
 * printed then.
 *
 * Needs a core with the timer registers (0xCC0, 0xCC1); older FPGA
 * images take an illegal-instruction trap. */
#ifndef SLOP_TIME_H
#define SLOP_TIME_H

#include <stdint.h>
#ifdef __linux__
#include <stdio.h>
#define SLOP_TIME_PRINTF printf
#else
#include "slop.h"
#define SLOP_TIME_PRINTF slop_printf
#endif

/* Core clock, if nothing better is known. */
#ifndef SLOP_CORE_HZ
#define SLOP_CORE_HZ 100000000ULL
#endif

#define SLOP_TIME_INLINE static inline __attribute__((always_inline, unused))

/* Forces x to be computed here, and its later uses to happen after. */
#define SLOP_KEEP(x) __asm__ volatile("" : "+r"(x) : : "memory")

typedef struct {
  uint64_t traps0, t0;
} slop_timer_t;

typedef struct {
  uint64_t cycles;     /* the block alone */
  uint64_t ns;
  uint32_t interrupts; /* taken during the block */
  uint32_t traps;      /* page faults, system calls and other exceptions */
} slop_time_t;

/* The raw registers. The start read is aligned, so that it and an
 * instruction behind it always arrive from the cache together. */
SLOP_TIME_INLINE uint64_t slop_time_raw_(void) {
  uint64_t v;
  __asm__ volatile("csrr %0, 0xcc0" : "=r"(v) : : "memory");
  return v;
}
SLOP_TIME_INLINE uint64_t slop_time_raw_aligned_(void) {
  uint64_t v;
  __asm__ volatile(".balign 8\n\tcsrr %0, 0xcc0" : "=r"(v) : : "memory");
  return v;
}
SLOP_TIME_INLINE uint64_t slop_time_traps_(void) {
  uint64_t v;
  __asm__ volatile("csrr %0, 0xcc1" : "=r"(v) : : "memory");
  return v;
}

/* What two reads with nothing between them measure. */
static inline __attribute__((unused)) uint64_t slop_timer_cost(void) {
  static uint64_t cost;
  if (cost == 0) {
    uint64_t best = ~0ULL;
    for (int i = 0; i < 4; i++) {
      uint64_t a, b;
      __asm__ volatile(".balign 8\n\tcsrr %0, 0xcc0\n\tcsrr %1, 0xcc0"
                       : "=&r"(a), "=r"(b) : : "memory");
      if (b - a < best) best = b - a;
    }
    cost = best;
  }
  return cost;
}

/* Clock frequency in Hz: slop_time_set_hz(), else on Linux the device
 * tree's timebase, else SLOP_CORE_HZ. */
static inline __attribute__((unused)) uint64_t *slop_time_hz_(void) {
  static uint64_t hz;
  return &hz;
}
static inline __attribute__((unused)) void slop_time_set_hz(uint64_t hz) {
  *slop_time_hz_() = hz;
}
static inline __attribute__((unused)) uint64_t slop_time_hz(void) {
  uint64_t *hz = slop_time_hz_();
  if (*hz == 0) {
    *hz = SLOP_CORE_HZ;
#ifdef __linux__
    FILE *f = fopen("/sys/firmware/devicetree/base/cpus/timebase-frequency", "rb");
    if (f != NULL) {
      unsigned char b[4];
      if (fread(b, 1, 4, f) == 4) {
        uint64_t v = ((uint64_t)b[0] << 24) | ((uint64_t)b[1] << 16) |
                     ((uint64_t)b[2] << 8) | b[3];
        if (v != 0) *hz = v;
      }
      fclose(f);
    }
#endif
  }
  return *hz;
}

/* Exact, rounded down; good for clocks below 18 GHz and 584 years. */
static inline __attribute__((unused)) uint64_t slop_cycles_to_ns(uint64_t cycles) {
  const uint64_t hz = slop_time_hz();
  return (cycles / hz) * 1000000000ULL + (cycles % hz) * 1000000000ULL / hz;
}

SLOP_TIME_INLINE slop_timer_t slop_timer_start(void) {
  slop_timer_t t;
  (void)slop_timer_cost(); /* measured before the first block, not in it */
  t.traps0 = slop_time_traps_();
  t.t0 = slop_time_raw_aligned_();
  return t;
}
SLOP_TIME_INLINE slop_time_t slop_timer_stop(slop_timer_t t) {
  const uint64_t t1 = slop_time_raw_();
  const uint64_t traps = slop_time_traps_();
  const uint64_t raw = t1 - t.t0, cost = slop_timer_cost();
  slop_time_t r;
  r.cycles = raw > cost ? raw - cost : 0;
  r.ns = slop_cycles_to_ns(r.cycles);
  r.interrupts = (uint32_t)traps - (uint32_t)t.traps0;
  r.traps = (uint32_t)(traps >> 32) - (uint32_t)(t.traps0 >> 32);
  return r;
}

/* Minimum, median and maximum of the undisturbed runs (of all runs if
 * every one was disturbed). Sorts r. */
typedef struct {
  slop_time_t min, median, max;
  int runs, disturbed;
} slop_time_stats_t;
static inline __attribute__((unused)) slop_time_stats_t slop_time_stats(slop_time_t *r,
                                                                        int n) {
  slop_time_stats_t s;
  int good = 0;
  for (int i = 0; i < n; i++) {
    if (r[i].interrupts == 0 && r[i].traps == 0) {
      const slop_time_t x = r[i];
      r[i] = r[good];
      r[good++] = x;
    }
  }
  s.runs = n;
  s.disturbed = n - good;
  if (good == 0) good = n;
  for (int i = 1; i < good; i++) {
    const slop_time_t x = r[i];
    int j = i;
    for (; j > 0 && r[j - 1].cycles > x.cycles; j--) r[j] = r[j - 1];
    r[j] = x;
  }
  s.min = r[0];
  s.median = r[(good - 1) / 2];
  s.max = r[good - 1];
  return s;
}

/* v with thousands separators; buf holds at least 27 characters. */
static inline __attribute__((unused)) const char *slop_time_fmt_(uint64_t v, char *buf) {
  char *p = buf + 26;
  int d = 0;
  *p = '\0';
  do {
    if (d != 0 && d % 3 == 0) *--p = ',';
    *--p = (char)('0' + v % 10);
    v /= 10;
    d++;
  } while (v != 0);
  return p;
}
static inline __attribute__((unused)) void slop_time_print(const char *name,
                                                           slop_time_t r) {
  char a[27], b[27];
  SLOP_TIME_PRINTF("%s: %s ns (%s cycles)", name, slop_time_fmt_(r.ns, a),
                   slop_time_fmt_(r.cycles, b));
  if (r.interrupts != 0 || r.traps != 0)
    SLOP_TIME_PRINTF(" disturbed: %u interrupts, %u traps", (unsigned)r.interrupts,
                     (unsigned)r.traps);
  SLOP_TIME_PRINTF("\n");
}
static inline __attribute__((unused)) void slop_time_print_stats(const char *name,
                                                                 slop_time_stats_t s) {
  char a[27], b[27], c[27];
  SLOP_TIME_PRINTF("%s: min %s ns, median %s ns, max %s ns (%d runs", name,
                   slop_time_fmt_(s.min.ns, a), slop_time_fmt_(s.median.ns, b),
                   slop_time_fmt_(s.max.ns, c), s.runs);
  if (s.disturbed != 0) SLOP_TIME_PRINTF(", %d disturbed", s.disturbed);
  SLOP_TIME_PRINTF(")\n");
}

/* The macros. Printing happens after the clock is read. */
#define SLOP_TIME_CAT2_(a, b) a##b
#define SLOP_TIME_CAT_(a, b) SLOP_TIME_CAT2_(a, b)
#define SLOP_TIME_BLOCK(name) SLOP_TIME_BLOCK_(name, __COUNTER__)
#define SLOP_TIME_BLOCK_(name, id)                                                   \
  for (int SLOP_TIME_CAT_(slop_once_, id) = 1; SLOP_TIME_CAT_(slop_once_, id);       \
       SLOP_TIME_CAT_(slop_once_, id) = 0)                                           \
    for (slop_timer_t SLOP_TIME_CAT_(slop_t_, id) = slop_timer_start();              \
         SLOP_TIME_CAT_(slop_once_, id);                                             \
         slop_time_print((name), slop_timer_stop(SLOP_TIME_CAT_(slop_t_, id))),      \
                      SLOP_TIME_CAT_(slop_once_, id) = 0)

#define SLOP_TIME_MAX_RUNS 64
typedef struct {
  int i, n;
  slop_time_t r[SLOP_TIME_MAX_RUNS];
} slop_time_runs_t;
static inline __attribute__((unused)) slop_time_runs_t slop_time_runs_(int n) {
  slop_time_runs_t s;
  s.i = 0;
  s.n = n < 1 ? 1 : n > SLOP_TIME_MAX_RUNS ? SLOP_TIME_MAX_RUNS : n;
  return s;
}
/* 1 while there are runs left; prints the summary after the last one. */
static inline __attribute__((unused)) int slop_time_more_(const char *name,
                                                          slop_time_runs_t *s) {
  if (s->i < s->n) return 1;
  slop_time_print_stats(name, slop_time_stats(s->r, s->n));
  return 0;
}
/* Runs the block `count` times (1 to SLOP_TIME_MAX_RUNS). */
#define SLOP_TIME_REPEAT(name, count) SLOP_TIME_REPEAT_(name, count, __COUNTER__)
#define SLOP_TIME_REPEAT_(name, count, id)                                           \
  for (slop_time_runs_t SLOP_TIME_CAT_(slop_r_, id) = slop_time_runs_(count);        \
       slop_time_more_((name), &SLOP_TIME_CAT_(slop_r_, id));                        \
       SLOP_TIME_CAT_(slop_r_, id).i++)                                              \
    for (slop_timer_t SLOP_TIME_CAT_(slop_t_, id) = slop_timer_start(),              \
                      *SLOP_TIME_CAT_(slop_p_, id) = &SLOP_TIME_CAT_(slop_t_, id);   \
         SLOP_TIME_CAT_(slop_p_, id);                                                \
         SLOP_TIME_CAT_(slop_r_, id).r[SLOP_TIME_CAT_(slop_r_, id).i] =              \
             slop_timer_stop(SLOP_TIME_CAT_(slop_t_, id)),                           \
                      SLOP_TIME_CAT_(slop_p_, id) = 0)

#ifdef __cplusplus
/* Times the rest of the enclosing scope: SlopScopeTimer t("name"); */
class SlopScopeTimer {
 public:
  explicit SlopScopeTimer(const char *name) : name_(name), t_(slop_timer_start()) {}
  ~SlopScopeTimer() { slop_time_print(name_, slop_timer_stop(t_)); }
  SlopScopeTimer(const SlopScopeTimer &) = delete;
  SlopScopeTimer &operator=(const SlopScopeTimer &) = delete;

 private:
  const char *name_;
  slop_timer_t t_;
};
#endif

#endif /* SLOP_TIME_H */
