// The two core models: today's in-order core and the planned out-of-order
// one (docs/CORE_MODEL.md). Both replay a trace and count cycles.
#ifndef SLOP_CORE_MODEL_MODEL_H_
#define SLOP_CORE_MODEL_MODEL_H_

#include <cstdint>
#include <vector>

#include "cache.h"
#include "predictor.h"
#include "trace.h"

// Caches, TLB and memory, the same for both models.
struct MemoryConfig {
  int icache = 8, iways = 2;   // KiB; out of order also 0: never misses
  int dcache = 16, dways = 4;
  int lat = 1;                 // cycles to the first word from memory
  int tlb = 32;                // entries, 0: every translation is free
  // Out of order only:
  int l2 = 0, l2ways = 8;      // KiB, 0: none
  int l2lat = 12;              // cycles to the first word from the L2
};

struct InOrderConfig {
  PredictorConfig pred;
  MemoryConfig mem;
  int lanes = 2;
  int btb = 16;       // target buffer entries (they hold the code at the target)
  int queue = 2;      // instructions waiting in ID
  int front = 0;      // extra stages between fetch and ID
  int load = 2;       // cycles from a load to an instruction that uses it
  int mul = 2, mulh = 3;
  int late = 0;       // 1: second ALU behind the memory stage, both lanes (#157)
};

// The queues hold an instruction from rename until it starts, the load
// queue until it retires, the store queue until it is in the cache.
struct OooConfig {
  PredictorConfig pred = {"tage:4096", 2, 16};
  MemoryConfig mem;
  int width = 2;        // instructions renamed and retired per cycle
  int fetch = 8;        // bytes per cycle, one aligned block
  int jumps = 1;        // taken branches fetch gets through per cycle
  int btb = 256;        // branches whose target fetch knows in time
  int btbmiss = 3;      // cycles until decode has the target otherwise
  int front = 5;        // cycles from fetch to rename
  int fq = 16;          // instructions waiting for rename
  int window = 24;      // reorder buffer
  int iqint = 8, iqmem = 8, iqmul = 4;
  int lq = 8, sq = 8;
  int snaps = 8;        // copies of the register map, one per open branch
  int pregs = 64;       // physical integer registers
  int alus = 2, branches = 1, mems = 1;  // started per cycle
  int alu = 1, load = 3, mul = 4;        // cycles until a user may start
  int recover = 3;      // cycles from a wrong branch's start to the next fetch
  int misses = 1;       // requests to memory at once
  // Yes or no:
  int pairbranch = 1;   // two branches may be renamed in one cycle
  int wholegroup = 0;   // rename waits until the second one has a place too
  int guessstores = 0;  // loads pass stores with unknown addresses unless they
                        // need them (a perfect guess: an upper limit)
  int halves = 0;       // ALUs in two halves, one cycle between them
  int early = 0;        // moves and small additions done while renaming
  int plantbug = 0;     // for the self-check: some wrong guesses cost nothing
};

struct Result {
  std::vector<uint64_t> cycles;  // per region of the trace
  std::vector<uint64_t> rtl;     // the same from the trace
  std::vector<uint64_t> insts;
  uint64_t wrong = 0, imiss = 0, dmiss = 0, walks = 0;  // inside the regions
  std::vector<uint64_t> retire;  // per instruction
};

Result RunInOrder(const Trace& t, const InOrderConfig& cfg);
Result RunOoo(const Trace& t, const OooConfig& cfg);

// ---- shared by both models ----

constexpr int kLineShift = 6;
constexpr int kBeats = 8;  // 64-bit bus beats of a line

int FpCycles(const Inst& x);  // cycles in EX, docs/CORE.md

struct Events {
  uint64_t imiss, dmiss, walks;
};
// Called as instruction i retires, with the events so far: adds those of a
// region at its end.
inline void CountEvents(const Trace& t, size_t i, size_t* region, Events now, Result* r) {
  if (*region == t.regions.size()) return;
  const Region& g = t.regions[*region];
  if (i != g.first && i != g.last) return;
  const uint64_t sign = i == g.first ? -1 : 1;
  r->imiss += sign * now.imiss;
  r->dmiss += sign * now.dmiss;
  r->walks += sign * now.walks;
  *region += i == g.last;
}

// Address space tag: user addresses of different processes are different
// memory. Kernel addresses (upper half) are shared.
inline uint64_t Tagged(uint64_t va, uint64_t asid) {
  return int64_t(va) < 0 ? va : va | asid << 40;
}
// Page of an address: the trace has no page sizes, so kernel text and the
// linear map count as 2 MiB pages, everything else as 4 KiB.
inline int PageShift(uint64_t va) { return va >= UINT64_C(0xffffffd600000000) ? 21 : 12; }
inline int LeafLevel(uint64_t va) { return PageShift(va) == 21 ? 1 : 0; }
// Where a page walk reads. Page tables are taken as dense: neighbours in the
// address space share a line.
inline uint64_t PteAddress(uint64_t va, int level) {
  const uint64_t offset = va >> (12 + 9 * level) << 3 & ((UINT64_C(1) << 56) - 1);
  return UINT64_C(1) << 62 | uint64_t(level) << 56 | offset;
}

#endif  // SLOP_CORE_MODEL_MODEL_H_
