/* Count what the hardware does in a block of code (#161): cache misses,
 * wrong branch guesses, waits. Bare metal; on Linux use perf stat.
 *
 *   static const uint8_t kEvents[] = {SLOP_MHPMEVENT_EVENT_BRANCH,
 *                                     SLOP_MHPMEVENT_EVENT_BRANCHMISS};
 *   slop_events_t e;
 *   slop_events_start(&e, kEvents, 2);
 *   work();
 *   slop_events_stop(&e);          // e.count[0], e.count[1]
 *
 * Up to 8 events at a time, counted by mhpmcounter3-10. The events are
 * in docs/CSRS.md (mhpmevent). Older FPGA images count nothing. */
#ifndef SLOP_EVENTS_H
#define SLOP_EVENTS_H

#include <stdint.h>
#include "slop.h"
#include "slop_csr.h"

#define SLOP_MAX_EVENTS 8

typedef struct {
  int n;
  uint64_t count[SLOP_MAX_EVENTS];
} slop_events_t;

#define SLOP_EVENTS_EACH_(X) X(0, 3) X(1, 4) X(2, 5) X(3, 6) X(4, 7) X(5, 8) X(6, 9) X(7, 10)

/* Everything older has been counted after this. */
SLOP_ALWAYS_INLINE void slop_events_settle_(void) {
  __asm__ volatile("fence\n .rept 12\n nop\n .endr" ::: "memory");
}

/* Counters 3 to 10, as a mask for mcountinhibit. */
#define SLOP_EVENTS_ALL_ 0x7f8UL

SLOP_ALWAYS_INLINE void slop_events_start(slop_events_t *e, const uint8_t *events, int n) {
  e->n = n < SLOP_MAX_EVENTS ? n : SLOP_MAX_EVENTS;
  slop_csr_set(mcountinhibit, SLOP_EVENTS_ALL_);
#define SLOP_X_(i, c)                                      \
  slop_csr_write(mhpmevent##c, (i) < e->n ? events[i] : 0); \
  slop_csr_write(mhpmcounter##c, 0);
  SLOP_EVENTS_EACH_(SLOP_X_)
#undef SLOP_X_
  slop_events_settle_();
  slop_csr_clear(mcountinhibit, SLOP_EVENTS_ALL_);
}

SLOP_ALWAYS_INLINE void slop_events_stop(slop_events_t *e) {
  slop_events_settle_();
  slop_csr_set(mcountinhibit, SLOP_EVENTS_ALL_);
#define SLOP_X_(i, c) e->count[i] = slop_csr_read(mhpmcounter##c);
  SLOP_EVENTS_EACH_(SLOP_X_)
#undef SLOP_X_
}

#endif
