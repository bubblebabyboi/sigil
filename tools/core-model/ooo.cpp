// The planned out-of-order core. Per cycle, in this order: retire, start
// ready instructions, rename, fetch. Only the right path is in the trace:
// after a wrong guess fetch waits for the branch and then for the recovery,
// and what a wrong path would do to the caches is not modelled.
#include <algorithm>
#include <deque>

#include "model.h"

namespace {

constexpr uint64_t kNever = ~UINT64_C(0);
constexpr size_t kNone = ~size_t(0);

// One instruction between rename and retirement.
struct Entry {
  size_t source[2] = {kNone, kNone};  // the instructions its operands come from
  uint64_t done = kNever;             // cycle a user of the result may start
  bool eliminated = false;            // done while renaming
  int half = 0;                       // ALU half it is sent to
};

struct Fill {
  uint64_t line, ready;
};

// L1 caches, TLB, optional L2 and memory. A miss is timed as in the RTL:
// request, `lat` cycles, 8 beats, replay.
struct Memory {
  MemoryConfig cfg;
  int misses;
  Cache l1i, l1d, l2, tlb;
  std::deque<Fill> fills;
  uint64_t bus_free = 0, walker_free = 0;
  Events seen = {0, 0, 0};
};

// Cycle in which the lookup repeated after the refill answers; kNever if no
// more requests fit. `now` is the cycle of the lookup that missed.
uint64_t Refill(Memory* m, Cache* l1, uint64_t line, uint64_t now) {
  while (!m->fills.empty() && m->fills.front().ready <= now) m->fills.pop_front();
  if (int(m->fills.size()) >= m->misses) return kNever;
  int lat = m->cfg.lat;
  if (m->cfg.l2) {
    if (Find(&m->l2, line)) {
      lat = m->cfg.l2lat;
    } else {
      lat += m->cfg.l2lat;
      Insert(&m->l2, line);
    }
  }
  const uint64_t first_beat = std::max(now + 1 + lat, m->bus_free);
  const uint64_t ready = first_beat + kBeats + 1;
  m->bus_free = first_beat + kBeats;
  if (Insert(l1, line)) m->bus_free += kBeats;  // the dirty victim
  m->fills.push_back({line, ready});
  return ready;
}

// When a lookup at `now` gets its line: now on a hit.
uint64_t Lookup(Memory* m, Cache* l1, uint64_t line, uint64_t now, uint64_t* counter) {
  if (l1->lines.empty()) return now;  // size 0: never misses
  if (Find(l1, line)) {
    for (const Fill& f : m->fills)
      if (f.line == line && f.ready > now) return f.ready;
    return now;
  }
  const uint64_t ready = Refill(m, l1, line, now);
  if (ready != kNever) ++*counter;
  return ready;
}

// The same for an access that cannot be repeated: it waits for a request.
uint64_t LookupWait(Memory* m, Cache* l1, uint64_t line, uint64_t now, uint64_t* counter) {
  uint64_t ready = Lookup(m, l1, line, now, counter);
  while (ready == kNever) ready = Lookup(m, l1, line, now = m->fills.front().ready, counter);
  return ready;
}

void MarkDirty(Memory* m, uint64_t line) {
  if (m->l1d.lines.empty()) return;
  if (Cache::Line* l = Find(&m->l1d, line)) l->dirty = true;
}

// When the translation is there.
uint64_t Translate(Memory* m, const Inst& x, uint64_t va, uint64_t asid, uint64_t now) {
  const uint64_t page = Tagged(va, asid) >> PageShift(va);
  if (x.priv == 3 || !m->cfg.tlb || Find(&m->tlb, page)) return now;
  uint64_t at = std::max(now, m->walker_free);
  for (int level = 2; level >= LeafLevel(va); level--)
    at = 1 + LookupWait(m, &m->l1d, PteAddress(va, level) >> kLineShift, at + 1, &m->seen.dmiss);
  m->seen.walks++;
  m->walker_free = at;
  Insert(&m->tlb, page);
  return at;
}

// Floating point, vector, CSR, fence, atomic and system instructions wait
// until the window is empty (#192). So do FP loads and stores: only integer
// registers are renamed.
bool Alone(const Inst& x) {
  return x.cls == kAmo || x.cls >= kFp || x.io || x.rd >= 32 || x.rs2 >= 32;
}

int AloneCycles(const Inst& x, const OooConfig& cfg, uint64_t rtl_cycles) {
  if (x.cls == kVector || x.io) return int(std::max<uint64_t>(1, rtl_cycles));
  if (x.cls == kFp) return FpCycles(x);
  if (x.cls == kAmo) return cfg.load + 1;
  if (x.cls == kLoad) return cfg.load;
  return 1;
}

bool IsMem(const Inst& x) { return x.cls == kLoad || x.cls == kStore; }
bool IsMul(const Inst& x) { return x.cls == kMul || x.cls == kMulh || x.cls == kDiv; }
// Branches that can be guessed wrong: a direct jump is checked in decode.
bool CanFail(const Inst& x) { return x.cls == kBranch || x.cls == kJalr; }

// A move or the addition of a small constant (addi, li, lui, mv).
bool SimpleAdd(const Inst& x) {
  if (x.cls != kAlu) return false;
  if (x.len == 4) return (x.insn & 0x707f) == 0x13 || (x.insn & 127) == 0x37;
  const int f3 = x.insn >> 13 & 7;
  if ((x.insn & 3) == 0) return true;
  if ((x.insn & 3) == 1) return f3 == 0 || f3 == 2 || f3 == 3;
  return f3 == 4 && !(x.insn >> 12 & 1);
}

}  // namespace

Result RunOoo(const Trace& t, const OooConfig& cfg) {
  const std::vector<Inst>& in = t.insts;
  const size_t n = in.size();
  Result r;
  r.retire.assign(n, 0);

  Predictor pred = MakePredictor(cfg.pred);
  std::vector<Guess> guess(n);
  std::vector<uint64_t> btb(cfg.btb, kNever);
  Memory mem;
  mem.cfg = cfg.mem;
  mem.misses = cfg.misses;
  mem.l1i = MakeCache(cfg.mem.icache * 1024 / 64 / cfg.mem.iways, cfg.mem.iways);
  mem.l1d = MakeCache(cfg.mem.dcache * 1024 / 64 / cfg.mem.dways, cfg.mem.dways);
  if (cfg.mem.l2) mem.l2 = MakeCache(cfg.mem.l2 * 1024 / 64 / cfg.mem.l2ways, cfg.mem.l2ways);
  mem.tlb = MakeCache(1, std::max(1, cfg.mem.tlb));

  // Everything between fetch and retirement, by index.
  size_t ring = 256;
  const int in_front = cfg.fq + cfg.width * cfg.front;
  while (ring < size_t(cfg.window + in_front + 64)) ring *= 2;
  std::vector<Entry> entry(ring);
  std::vector<uint64_t> arrives(ring, 0);  // cycle rename may take it
  auto at = [&](size_t i) -> Entry& { return entry[i & (ring - 1)]; };

  size_t retired = 0, renamed = 0, fetched = 0;  // next instruction of each step
  size_t writer[64];                             // last writer of a register
  std::fill(writer, writer + 64, kNone);
  std::vector<size_t> q_int, q_mem, q_mul;       // not started, oldest first
  std::deque<size_t> written;                    // retired stores not in the D$ yet
  int loads = 0, stores = 0, snaps = 0, regs = 0, halves[2] = {0, 0};
  uint64_t div_free = 0, resume = 1;             // resume: next fetch
  size_t waits_for = kNone;                      // wrong guess that stopped fetch
  bool alone = false;                            // the window holds one instruction
  size_t region = 0;
  size_t writing = kNone;                        // store whose line is there at write_at
  uint64_t write_at = 0, asid = 0;

  auto ready = [&](size_t source, uint64_t now) {
    return source == kNone || source < retired || at(source).done <= now;
  };

  for (uint64_t now = 1; retired < n; now++) {
    // ---- Retire ----
    for (int k = 0; k < cfg.width && retired < renamed; k++) {
      const size_t i = retired;
      const Inst& x = in[i];
      const bool store = x.cls == kStore && !alone;
      if (at(i).done > now || (store && !ready(at(i).source[1], now))) break;
      if (store) written.push_back(i);
      if (x.cls == kLoad && !alone) loads--;
      if (x.rd != 0 && x.rd < 32) regs--;
      if (x.cls == kCsr && x.insn >> 20 == 0x180) asid = x.aux >> 44 & 0xffff;
      Train(&pred, x, guess[i]);
      r.retire[i] = now;
      CountEvents(t, i, &region, mem.seen, &r);
      retired++;
      if (waits_for == i) {  // xRET and the like, or a trap behind it
        waits_for = kNone;
        resume = now + cfg.recover;
      }
      if (alone) {
        alone = false;
        break;
      }
    }

    // ---- Start: oldest ready first ----
    int alus = cfg.alus, branches = cfg.branches;
    int half_free[2] = {(cfg.alus + 1) / 2, cfg.alus / 2};
    for (size_t k = 0; k < q_int.size() && alus > 0;) {
      const size_t i = q_int[k];
      const Inst& x = in[i];
      Entry& e = at(i);
      bool go = !CanFail(x) || branches > 0;
      for (size_t s : e.source) {
        // A result reaches the other half one cycle later.
        const bool other = cfg.halves && s != kNone && s >= retired && !IsMem(in[s]) &&
                           !IsMul(in[s]) && at(s).half != e.half;
        go = go && ready(s, now - other);
      }
      if (cfg.halves && half_free[e.half] == 0) go = false;
      if (!go) {
        k++;
        continue;
      }
      alus--;
      if (cfg.halves) {
        half_free[e.half]--;
        halves[e.half]--;
      }
      e.done = now + cfg.alu;
      if (CanFail(x)) {
        branches--;
        snaps--;
        if (waits_for == i && guess[i].wrong) {
          waits_for = kNone;
          resume = now + cfg.recover;
        }
      }
      q_int.erase(q_int.begin() + long(k));
    }
    int mems = cfg.mems, ports = cfg.mems;
    bool unknown_store = false;
    for (size_t k = 0; k < q_mem.size() && mems > 0;) {
      const size_t i = q_mem[k];
      const Inst& x = in[i];
      Entry& e = at(i);
      bool go = ready(e.source[0], now);
      uint64_t done = now + 1;
      if (x.cls == kStore) {
        // Its address goes to the store queue; the data follows on its own.
        if (!go) unknown_store = true;
      } else if (go) {
        const size_t s = x.store ? i - x.store : kNone;
        const bool queued =
            s != kNone && (s >= retired || (!written.empty() && s >= written.front()));
        if (unknown_store && !cfg.guessstores) {
          go = false;
        } else if (queued) {
          // The store queue has the data. A store with only a part of it
          // has to reach the cache first.
          go = x.covered &&
               (s < retired || (at(s).done <= now + 1 && ready(at(s).source[1], now)));
          done = now + cfg.load;
        } else if (ports > 0) {
          const uint64_t pa = Translate(&mem, x, x.aux, asid, now + cfg.load - 1);
          const uint64_t data =
              Lookup(&mem, &mem.l1d, Tagged(x.aux, asid) >> kLineShift, pa, &mem.seen.dmiss);
          go = data != kNever;
          done = data + 1;
          ports--;
        } else {
          go = false;
        }
      }
      if (!go) {
        k++;
        continue;
      }
      mems--;
      e.done = done;
      q_mem.erase(q_mem.begin() + long(k));
    }
    for (size_t k = 0; k < q_mul.size(); k++) {
      const size_t i = q_mul[k];
      const Inst& x = in[i];
      if (!ready(at(i).source[0], now) || !ready(at(i).source[1], now)) continue;
      if (x.cls == kDiv && now < div_free) continue;
      at(i).done = now + (x.cls == kDiv ? x.aux + 1 : cfg.mul);
      if (x.cls == kDiv) div_free = now + x.aux;
      q_mul.erase(q_mul.begin() + long(k));
      break;
    }
    // A retired store is written in a cycle in which no load needs the port.
    if (ports > 0 && !written.empty()) {
      const Inst& x = in[written.front()];
      const uint64_t line = Tagged(x.aux, asid) >> kLineShift;
      if (writing != written.front()) {
        const uint64_t pa = Translate(&mem, x, x.aux, asid, now);
        write_at = Lookup(&mem, &mem.l1d, line, pa, &mem.seen.dmiss);
        if (write_at != kNever) writing = written.front();
      }
      if (writing == written.front() && now >= write_at) {
        MarkDirty(&mem, line);
        written.pop_front();
        stores--;
      }
    }

    // ---- Rename ----
    auto fits = [&](size_t i) {
      const Inst& x = in[i];
      if (Alone(x)) return i == retired && written.empty();
      if (i - retired >= size_t(cfg.window)) return false;
      if (x.rd != 0 && regs + 32 >= cfg.pregs) return false;
      if (IsMem(x))
        return int(q_mem.size()) < cfg.iqmem &&
               (x.cls == kLoad ? loads < cfg.lq : stores < cfg.sq);
      if (IsMul(x)) return int(q_mul.size()) < cfg.iqmul;
      if (CanFail(x) && snaps >= cfg.snaps) return false;
      return int(q_int.size()) < cfg.iqint || (cfg.early && SimpleAdd(x));
    };
    auto arrived = [&](size_t i) { return i < fetched && arrives[i & (ring - 1)] <= now; };
    bool branch_seen = false;
    for (int k = 0; k < cfg.width && !alone && arrived(renamed) && fits(renamed); k++) {
      const size_t i = renamed;
      const Inst& x = in[i];
      if (cfg.wholegroup && k == 0 && arrived(i + 1) && !Alone(in[i + 1]) && !fits(i + 1)) break;
      if (CanFail(x)) {
        if (branch_seen && !cfg.pairbranch) break;
        branch_seen = true;
      }
      Entry& e = at(i);
      e = Entry();
      const uint8_t reads[2] = {x.rs1, x.rs2};
      for (int s = 0; s < 2; s++) {
        size_t from = reads[s] ? writer[reads[s]] : kNone;
        // Behind an eliminated instruction: wait for what it waited for.
        if (from != kNone && from >= retired && at(from).eliminated) from = at(from).source[0];
        e.source[s] = from;
      }
      renamed++;
      if (x.rd != 0) writer[x.rd] = i;
      if (x.rd != 0 && x.rd < 32) regs++;
      if (Alone(x)) {
        alone = true;
        e.done = now + 1 + AloneCycles(x, cfg, i ? x.rtl - in[i - 1].rtl : 1);
        if (!x.io && (IsMem(x) || x.cls == kAmo)) {
          const uint64_t pa = Translate(&mem, x, x.aux, asid, now);
          const uint64_t line = Tagged(x.aux, asid) >> kLineShift;
          e.done += LookupWait(&mem, &mem.l1d, line, pa, &mem.seen.dmiss) - now;
          if (x.cls != kLoad) MarkDirty(&mem, line);
        }
        break;
      }
      if (cfg.early && SimpleAdd(x)) {
        // Done, but it still takes its place in the window.
        e.eliminated = true;
        if (e.source[0] == kNone) e.source[0] = e.source[1];
        e.done = now + 1;
      } else if (IsMem(x)) {
        q_mem.push_back(i);
        (x.cls == kLoad ? loads : stores)++;
      } else if (IsMul(x)) {
        q_mul.push_back(i);
      } else {
        if (cfg.halves) {
          // To the half an unfinished operand comes from, unless that one
          // has much more to do.
          int half = -1;
          for (size_t s : e.source)
            if (!ready(s, now) && !IsMem(in[s]) && !IsMul(in[s])) half = at(s).half;
          if (half < 0 || halves[half] > halves[1 - half] + 6) half = halves[0] > halves[1];
          e.half = half;
          halves[half]++;
        }
        q_int.push_back(i);
        if (CanFail(x)) snaps++;
      }
    }

    // ---- Fetch: one aligned block per cycle ----
    if (waits_for != kNone || now < resume || fetched == n) continue;
    if (int(fetched - renamed) >= in_front) continue;
    const Inst& first = in[fetched];
    const uint64_t pa = Translate(&mem, first, first.pc, asid, now);
    const uint64_t there =
        Lookup(&mem, &mem.l1i, Tagged(first.pc, asid) >> kLineShift, pa, &mem.seen.imiss);
    if (there > now) {
      resume = there == kNever ? now + 1 : there;
      continue;
    }
    uint64_t block = first.pc / cfg.fetch;
    for (int jumps = 0; fetched < n && int(fetched - renamed) < in_front;) {
      const size_t i = fetched;
      const Inst& x = in[i];
      if (x.pc / cfg.fetch != block) break;
      // The end of an instruction that crosses comes with the next block.
      const bool crosses = (x.pc + x.len - 1) / cfg.fetch != block;
      arrives[i & (ring - 1)] = now + cfg.front + crosses;
      guess[i] = Predict(&pred, x);
      fetched++;
      // The mistake of an early version: a branch that crosses two blocks
      // was never looked at. The self-check has to notice it.
      if (cfg.plantbug && crosses) break;
      if (guess[i].wrong || x.cls == kSystem || (fetched < n && in[fetched].trap)) {
        waits_for = i;
        break;
      }
      if (x.taken) {
        uint64_t* target = &btb[(x.pc >> 1) % btb.size()];
        const bool known = *target == x.pc || pred.kind == Predictor::kPerfect;
        *target = x.pc;
        if (!known) resume = now + cfg.btbmiss + crosses;
        else if (crosses) resume = now + 2;
        if (!known || crosses || ++jumps == cfg.jumps || fetched == n) break;
        block = in[fetched].pc / cfg.fetch;
      } else if (crosses) {
        break;
      }
    }
  }

  for (const Region& g : t.regions) {
    r.cycles.push_back(r.retire[g.last] - r.retire[g.first]);
    r.rtl.push_back(in[g.last].rtl - in[g.first].rtl);
    r.insts.push_back(g.last - g.first);
    for (size_t i = g.first; i < g.last; i++) r.wrong += guess[i].wrong;
  }
  return r;
}
