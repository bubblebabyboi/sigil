#include "predictor.h"

#include <cstdio>
#include <cstdlib>

namespace {

constexpr size_t kIndirectEntries = 1024;

int Log2(size_t n) { return 63 - __builtin_clzll(n); }

// The newest n outcomes folded into `width` bits.
uint32_t Fold(const Predictor& p, int n, int width) {
  uint32_t r = 0;
  const int have = int(p.history.size());
  for (int i = 0; i < n && i < have; i++) r ^= uint32_t(p.history[have - 1 - i]) << (i % width);
  return r;
}

void Count(int8_t* c, bool up, int low, int high) {
  if (up && *c < high) ++*c;
  if (!up && *c > low) --*c;
}

void PredictDirection(const Predictor& p, const Inst& x, Guess* g) {
  const uint64_t pc = x.pc >> 1;
  uint64_t index = pc;
  if (p.kind == Predictor::kGshare) index ^= p.recent;
  g->index[0] = index & (p.base.size() - 1);
  g->taken = p.base[g->index[0]] >= 2;
  if (p.kind != Predictor::kTage) return;
  // The table with the longest history that knows this branch decides.
  const uint32_t base_index = g->index[0];
  const bool base_taken = g->taken;
  g->other_taken = g->provider_taken = base_taken;
  for (size_t i = 0; i < p.tables.size(); i++) {
    const int lg = Log2(p.tables[i].size());
    g->index[i] = (pc ^ pc >> lg ^ Fold(p, p.lengths[i], lg)) & (p.tables[i].size() - 1);
    g->tag[i] = (pc ^ Fold(p, p.lengths[i], 10) ^ Fold(p, p.lengths[i], 9) << 1) & 1023;
    const TaggedEntry& e = p.tables[i][g->index[i]];
    if (e.tag != g->tag[i]) continue;
    g->other_taken = g->provider_taken;
    g->provider_taken = e.counter >= 0;
    g->provider = int8_t(i);
  }
  g->taken = g->provider_taken;
  if (g->provider < 0) g->index[0] = base_index;
}

uint64_t PredictTarget(Predictor* p, const Inst& x) {
  const uint64_t pc = x.pc >> 1;
  Predictor::Target* last = &p->last[pc & (kIndirectEntries - 1)];
  uint64_t to = last->pc == x.pc ? last->to : 0;
  if (p->indirect == 2) {
    // Two tables chosen by the last 3 and the last 16 indirect targets.
    const uint64_t near = p->path & 0xfff;
    Predictor::Target* n =
        &p->near_path[(pc ^ near * 5 ^ (near >> 5)) & (kIndirectEntries - 1)];
    Predictor::Target* f = &p->far_path[(pc ^ (p->path * 0x9e3779b97f4a7c15u) >> 52) &
                                        (kIndirectEntries - 1)];
    if (n->pc == x.pc) to = n->to;
    if (f->pc == x.pc) to = f->to;
    *n = *f = {x.pc, x.next};
    p->path = p->path << 4 ^ x.next >> 1;
  }
  *last = {x.pc, x.next};
  return to;
}

}  // namespace

Predictor MakePredictor(const PredictorConfig& cfg) {
  Predictor p;
  const size_t colon = cfg.direction.find(':');
  const std::string kind = cfg.direction.substr(0, colon);
  const size_t n = colon == std::string::npos ? 1 : std::atoi(cfg.direction.c_str() + colon + 1);
  if (n == 0 || (n & (n - 1)) != 0 || cfg.returns < 1) {
    std::fprintf(stderr, "core-model: bad predictor %s\n", cfg.direction.c_str());
    std::exit(2);
  }
  p.kind = Predictor::kCounters;
  if (kind == "perfect") p.kind = Predictor::kPerfect;
  else if (kind == "gshare") p.kind = Predictor::kGshare;
  else if (kind == "tage") p.lengths = {6, 18, 54, 128};
  else if (kind == "tagebig") p.lengths = {5, 12, 27, 54, 110, 200};
  else if (kind != "counters") {
    std::fprintf(stderr, "core-model: unknown predictor %s\n", cfg.direction.c_str());
    std::exit(2);
  }
  p.base.assign(n, 1);
  if (!p.lengths.empty()) {
    p.kind = Predictor::kTage;
    p.tables.assign(p.lengths.size(), std::vector<TaggedEntry>(n));
  }
  p.indirect = cfg.indirect;
  p.stack.assign(cfg.returns, 0);
  p.last.resize(kIndirectEntries);
  p.near_path.resize(kIndirectEntries);
  p.far_path.resize(kIndirectEntries);
  return p;
}

Guess Predict(Predictor* p, const Inst& x) {
  Guess g;
  if (x.cls == kBranch) {
    g.taken = x.taken;
    if (p->kind != Predictor::kPerfect) {
      PredictDirection(*p, x, &g);
      p->recent = p->recent << 1 | x.taken;
      if (p->kind == Predictor::kTage) {
        p->history.push_back(x.taken);
        if (p->history.size() > 4096) p->history.erase(p->history.begin(), p->history.begin() + 2048);
      }
    }
    g.wrong = g.taken != x.taken;
  } else if (x.ret) {
    p->top = (p->top + p->stack.size() - 1) % p->stack.size();
    g.wrong = p->stack[p->top] != x.next;
  } else if (x.cls == kJalr) {
    g.wrong = p->indirect == 0 || PredictTarget(p, x) != x.next;
  }
  if (x.call) {
    p->stack[p->top] = x.pc + x.len;
    p->top = (p->top + 1) % p->stack.size();
  }
  if (p->kind == Predictor::kPerfect) g.wrong = false;
  return g;
}

bool LooksTaken(const Predictor& p, const Inst& x) {
  if (x.cls != kBranch) return x.cls == kJal || x.ret;
  if (p.kind == Predictor::kPerfect) return x.taken;
  Guess g;
  PredictDirection(p, x, &g);
  return g.taken;
}

void Train(Predictor* p, const Inst& x, const Guess& g) {
  if (x.cls != kBranch || p->kind == Predictor::kPerfect) return;
  if (p->kind != Predictor::kTage) {
    Count(&p->base[g.index[0]], x.taken, 0, 3);
    return;
  }
  if (g.provider < 0) {
    Count(&p->base[(x.pc >> 1) & (p->base.size() - 1)], x.taken, 0, 3);
  } else {
    TaggedEntry* e = &p->tables[g.provider][g.index[g.provider]];
    if (e->tag == g.tag[g.provider]) {
      Count(&e->counter, x.taken, -4, 3);
      if (g.provider_taken != g.other_taken) {
        if (g.provider_taken == x.taken) e->useful += e->useful < 3;
        else e->useful -= e->useful > 0;
      }
    }
  }
  if (!g.wrong) return;
  // A wrong guess takes an entry in a table with a longer history.
  const size_t from = g.provider + 1;
  for (size_t i = from; i < p->tables.size(); i++) {
    TaggedEntry* e = &p->tables[i][g.index[i]];
    if (e->useful != 0) continue;
    *e = {g.tag[i], int8_t(x.taken ? 0 : -1), 0};
    return;
  }
  for (size_t i = from; i < p->tables.size(); i++) p->tables[i][g.index[i]].useful--;
}
