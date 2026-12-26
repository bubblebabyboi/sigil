// Tag stores of the core model: caches and TLB.
#ifndef SLOP_CORE_MODEL_CACHE_H_
#define SLOP_CORE_MODEL_CACHE_H_

#include <cstdint>
#include <vector>

// Set-associative with one round-robin pointer for all sets, like
// rtl/core/slop_icache.sv, slop_dcache.sv and (with one set) the TLB.
struct Cache {
  struct Line { uint64_t tag = ~UINT64_C(0); bool dirty = false; };
  int sets = 1, ways = 1;
  uint64_t next = 0;
  std::vector<Line> lines;
};

inline Cache MakeCache(int sets, int ways) {
  Cache c;
  c.sets = sets;
  c.ways = ways;
  c.lines.resize(size_t(sets) * ways);
  return c;
}

inline Cache::Line* Find(Cache* c, uint64_t line) {
  Cache::Line* set = &c->lines[(line % c->sets) * c->ways];
  for (int w = 0; w < c->ways; w++)
    if (set[w].tag == line) return &set[w];
  return nullptr;
}

// Puts a line in; returns whether a dirty one was thrown out.
inline bool Insert(Cache* c, uint64_t line) {
  Cache::Line* set = &c->lines[(line % c->sets) * c->ways];
  Cache::Line* victim = nullptr;
  for (int w = c->ways - 1; w >= 0; w--)
    if (set[w].tag == ~UINT64_C(0)) victim = &set[w];
  if (!victim) victim = &set[c->next++ % c->ways];
  const bool dirty = victim->dirty;
  *victim = {line, false};
  return dirty;
}

#endif  // SLOP_CORE_MODEL_CACHE_H_
