// Today's core, cycle by cycle, from rtl/core/slop_core.sv and the caches:
// fetch buffer, queue of two in ID, two lanes, one memory port, a pipeline
// that stops as a whole while MEM waits. A wrong path is not in the trace;
// only the code it fetches is modelled, none of its loads.
#include <algorithm>
#include <cstdio>
#include <deque>

#include "model.h"

namespace {

constexpr uint64_t kNever = ~UINT64_C(0);

// One transaction at a time; cycle numbers are when the first beat is sent.
struct Bus {
  uint64_t free_at = 0;
  int lat = 1;
};

// Sends a request at the first possible cycle >= now.
bool Send(Bus* bus, uint64_t now, uint64_t* last_beat, bool write) {
  if (now < bus->free_at) return false;
  // A read answers after `lat`, one beat per cycle. A write sends its beats
  // first and gets one answer.
  *last_beat = write ? now + kBeats - 1 + bus->lat : now + bus->lat + kBeats - 1;
  bus->free_at = *last_beat + 1;
  return true;
}

struct ICache {
  Cache tags;
  uint64_t lookup = kNever;  // line of the request being looked up
  uint64_t miss = kNever;    // line being filled
  bool requested = false;
  uint64_t replay_at = 0;    // cycle of the lookup after the refill
};

// Data cache: rtl/core/slop_dcache.sv, with the look-ahead and the store
// buffer of one entry.
struct DCache {
  enum State { kIdle, kLookup, kReadVictim, kWriteBack, kWait, kFill } state = kIdle;
  Cache tags;
  uint64_t until = 0;       // last cycle of the current state
  uint64_t line = 0;        // line being filled
  bool ahead = false, ahead_data = false;
  uint64_t ahead_dw = 0;    // doubleword read ahead in the last cycle
  bool store_buffered = false;
};

struct Access {
  uint64_t addr = 0;  // tagged with the address space
  bool store = false;
  bool valid = false;
  bool walker = false;
};

// One cycle of the data cache. `op` is the access waiting for an answer,
// `next` the one EX (or the second phase of an AMO) announces. Returns
// true in the cycle op is answered.
bool StepDCache(DCache* d, Bus* bus, const Access& op, const Access& next, uint64_t now,
                uint64_t* misses) {
  bool done = false, looked_up = false;
  bool slow = false;
  if (d->state == DCache::kIdle && op.valid) {
    const bool match = d->ahead && !op.walker && d->ahead_dw == op.addr >> 3 &&
                       (d->ahead_data || op.store);
    if (match) looked_up = true;
    else slow = true;
  } else if (d->state == DCache::kLookup) {
    looked_up = true;
  }
  const bool port_free = (d->state == DCache::kIdle && !slow) || d->state == DCache::kLookup;
  bool drain = false;
  if (d->state == DCache::kIdle) {
    const bool store_now = op.valid && op.store;
    drain = d->store_buffered && (store_now || (!slow && !(next.valid && !next.store)));
  } else if (d->state == DCache::kLookup) {
    drain = d->store_buffered && !(next.valid && !next.store);
  } else if (d->state == DCache::kReadVictim || d->state == DCache::kWait) {
    drain = d->store_buffered;
  }
  d->ahead = port_free && next.valid;
  d->ahead_data = d->ahead && !next.store && !drain;
  d->ahead_dw = next.addr >> 3;
  if (drain) d->store_buffered = false;

  if (slow) d->state = DCache::kLookup;
  if (looked_up) {
    Cache::Line* line = Find(&d->tags, op.addr >> kLineShift);
    if (line) {
      done = true;
      d->state = DCache::kIdle;
      if (op.store) {
        line->dirty = true;
        d->store_buffered = true;
      }
    } else {
      ++*misses;
      d->line = op.addr >> kLineShift;
      if (Insert(&d->tags, d->line)) {
        d->state = DCache::kReadVictim;
        d->until = now + kBeats + 1 + (d->store_buffered ? 1 : 0);
      } else {
        d->state = DCache::kWait;
      }
      return false;
    }
  } else if (d->state == DCache::kReadVictim && now == d->until) {
    d->state = DCache::kWriteBack;
    d->until = kNever;
    return false;
  }
  if (d->state == DCache::kWriteBack) {
    if (d->until == kNever) Send(bus, now, &d->until, true);
    else if (now == d->until) d->state = DCache::kWait;
  } else if (d->state == DCache::kWait) {
    if (Send(bus, now, &d->until, false)) {
      d->state = DCache::kFill;
      d->until += 1;  // replay
    }
  } else if (d->state == DCache::kFill && now == d->until) {
    d->state = DCache::kLookup;
  }
  return done;
}

// Page walks, one at a time through the data cache.
struct Walker {
  bool active = false, fetch = false;
  uint64_t va = 0;
  int level = 0, leaf = 0;
};

Access WalkAccess(const Walker& w) {
  Access a;
  a.valid = w.active;
  a.walker = true;
  a.addr = PteAddress(w.va, w.level);
  return a;
}

struct Slot {
  size_t index;
  uint64_t ready;  // cycle it may leave ID from
};

struct Issued {
  size_t index;
  uint64_t ex;  // pipeline time in EX
};

bool PlainPair(uint8_t c) {
  return c == kAlu || c == kBext || c == kMul || c == kMulh || c == kLoad || c == kStore ||
         c == kBranch || c == kJal || c == kJalr;
}

bool Depends(const Inst& younger, const Inst& older) {
  return older.rd != 0 && (younger.rs1 == older.rd || younger.rs2 == older.rd ||
                           younger.rs3 == older.rd || younger.rd == older.rd);
}

bool PrivilegedCsrWrite(const Inst& x) {
  const int f3 = x.insn >> 12 & 7, field = x.insn >> 15 & 31;
  return x.cls == kCsr && (x.insn >> 28 & 3) != 0 && ((f3 & 3) == 1 || field != 0);
}

}  // namespace

int FpCycles(const Inst& x) {
  const uint32_t op = x.insn & 127;
  if (op != 0x53) return 7;  // fused multiply-add
  const bool d = x.insn >> 25 & 1;
  switch (x.insn >> 27) {
    case 0x00: case 0x01: case 0x02: return 5;
    case 0x03: case 0x0b: return d ? 32 : 17;
    case 0x04: case 0x1e: return 1;
    case 0x1c: return (x.insn >> 12 & 7) == 0 ? 1 : 2;
    case 0x05: case 0x14: return 2;
    default: return 3;  // conversions
  }
}

Result RunInOrder(const Trace& t, const InOrderConfig& cfg) {
  const std::vector<Inst>& in = t.insts;
  const size_t n = in.size();
  Result r;
  r.retire.assign(n, 0);

  Predictor pred = MakePredictor(cfg.pred);
  std::vector<Guess> guess(n);
  Bus bus;
  bus.lat = cfg.mem.lat;
  ICache ic;
  ic.tags = MakeCache(cfg.mem.icache * 1024 / 64 / cfg.mem.iways, cfg.mem.iways);
  DCache dc;
  dc.tags = MakeCache(cfg.mem.dcache * 1024 / 64 / cfg.mem.dways, cfg.mem.dways);
  Cache tlb = MakeCache(1, std::max(1, cfg.mem.tlb));
  Walker walk;
  uint64_t asid = 0;

  // Fetch.
  size_t f = 0;                         // next instruction to hand to ID
  bool have[2] = {false, false};        // doubleword of pc, and the next one
  bool pending = false, drop = false;   // request on its way / not wanted any more
  int pending_slot = 0;
  bool wrong_path = false;
  uint64_t stray = 0;                   // next doubleword of the wrong path
  int strays = 0;                       // how many more the front end has room for
  uint64_t stray_target = kNever;       // wrong target on its way
  bool straddle = false;
  bool at_target = true;                // slot 0 is still the last target's
  uint64_t fetch_from = 0;              // first cycle with the new pc
  uint64_t checked_page = kNever;       // page whose PMP verdict is known
  std::vector<uint64_t> target_buffer(std::max(1, cfg.btb), kNever);

  // Execution. `p` is pipeline time: it stands still while MEM waits.
  std::deque<Slot> id;
  std::deque<Issued> ex;                // issued, not retired
  uint64_t p = 0;
  uint64_t ready[64] = {0};             // p at which a reader may be in EX
  uint64_t ex_free = 0;                 // first cycle after a long operation
  uint64_t id_wait = 0;                 // p before which nothing enters EX
  uint64_t redirect_p = kNever;         // p at which EX (or MEM) sees the wrong guess
  uint64_t trap_p = kNever;
  size_t retired = 0;
  bool amo_store = false;               // AMO: read phase done
  size_t mem_done = kNever;             // access already answered
  uint64_t io_until = 0;

  Events seen = {0, 0, 0};
  size_t region = 0;

  for (uint64_t now = 1; retired < n; now++) {
    // ---- MEM ----
    Access op, next;
    size_t op_index = kNever;
    for (const Issued& s : ex) {
      const Inst& x = in[s.index];
      if (x.cls != kLoad && x.cls != kStore && x.cls != kAmo) continue;
      const uint64_t at = s.ex + cfg.load - 1;
      if (at == p && s.index != mem_done) op_index = s.index;
      if (at == p + 1) {
        next.valid = !x.io;
        next.addr = Tagged(x.aux, asid);
        next.store = x.cls == kStore;
      }
    }
    bool stall = false;
    if (op_index != kNever) {
      const Inst& x = in[op_index];
      const uint64_t page = Tagged(x.aux, asid) >> PageShift(x.aux);
      if (x.io) {
        // An uncached access takes as long as it did in the RTL.
        if (io_until == 0) io_until = now + (x.rtl - in[op_index ? op_index - 1 : 0].rtl);
        stall = now + 1 < io_until;
        if (!stall) io_until = 0;
      } else if (cfg.mem.tlb && x.priv != 3 && !Find(&tlb, page)) {
        stall = true;
        if (!walk.active || walk.fetch) {
          walk = {true, false, x.aux, 2, LeafLevel(x.aux)};
          seen.walks++;
        }
      } else {
        op.valid = true;
        op.addr = Tagged(x.aux, asid);
        const bool amo = x.cls == kAmo && x.insn >> 27 != 2 && x.insn >> 27 != 3;
        op.store = x.cls == kStore || (amo && amo_store) || x.insn >> 27 == 3;
        if (x.cls == kLoad) op.store = false;
        if (amo && !amo_store) next = {op.addr, true, true, false};
        stall = true;
      }
    }
    if (!op.valid && walk.active) op = WalkAccess(walk);
    if (StepDCache(&dc, &bus, op, next, now, &seen.dmiss)) {
      if (op.walker) {
        if (walk.level-- == walk.leaf) {
          Insert(&tlb, Tagged(walk.va, asid) >> PageShift(walk.va));
          walk.active = false;
        }
      } else {
        const Inst& x = in[op_index];
        if (x.cls == kAmo && !op.store && x.insn >> 27 != 2) {
          amo_store = true;
        } else {
          amo_store = false;
          stall = false;
        }
      }
    }

    // ---- WB ----
    if (!stall) {
      while (!ex.empty() && ex.front().ex + cfg.load == p) {
        r.retire[ex.front().index] = now;
        CountEvents(t, ex.front().index, &region, seen, &r);
        retired++;
        ex.pop_front();
      }
    }

    // ---- EX: wrong guesses ----
    const bool redirect = !stall && (p == redirect_p || p == trap_p) && now >= ex_free;
    // ---- ID ----
    if (!stall && now + 1 >= ex_free && p + 1 >= id_wait && !redirect) {
      int issued = 0;
      const Inst* older = nullptr;
      while (issued < cfg.lanes && !id.empty() && id.front().ready <= now) {
        const size_t i = id.front().index;
        const Inst& x = in[i];
        if (older) {
          if (!PlainPair(older->cls) || !PlainPair(x.cls)) break;
          if (older->cls != kAlu && x.cls != kAlu) break;
          if (Depends(x, *older)) break;
        }
        // Operands at the start of EX; the late ALU reads them after MEM.
        uint64_t need = std::max({ready[x.rs1], ready[x.rs2], ready[x.rs3]});
        const bool alu = x.cls == kAlu || x.cls == kBext || x.cls == kBranch;
        bool late = false;
        if (need > p + 1 && cfg.late && alu && need <= p + 1 + cfg.load) late = true;
        else if (need > p + 1) break;
        int latency = 1;
        if (x.cls == kLoad || x.cls == kAmo) latency = cfg.load;
        if (x.cls == kMul) latency = cfg.mul;
        if (x.cls == kMulh) latency = cfg.mulh;
        if (late) latency += cfg.load;
        if (x.rd) ready[x.rd] = p + 1 + latency;
        int busy = 1;
        if (x.cls == kDiv) busy = int(x.aux);
        if (x.cls == kFp) busy = FpCycles(x);
        if (x.cls == kVector) busy = std::max(1, int(x.rtl - in[i ? i - 1 : 0].rtl));
        if (busy > 1) ex_free = now + 1 + busy;
        if (PrivilegedCsrWrite(x)) id_wait = p + 3;
        ex.push_back({i, p + 1});
        if (guess[i].wrong || x.cls == kSystem) redirect_p = p + 1 + (late ? cfg.load : 0);
        if (i + 1 < n && in[i + 1].trap) trap_p = p + 1 + cfg.load + 1;
        if (x.cls == kCsr && x.insn >> 20 == 0x180) asid = x.aux >> 44 & 0xffff;
        // The counters learn when a branch leaves EX.
        Train(&pred, x, guess[i]);
        older = &x;
        id.pop_front();
        issued++;
        if (busy > 1 || !PlainPair(x.cls)) break;
      }
    }

    // ---- Instruction cache: answer to last cycle's request ----
    bool answer = false;
    if (ic.lookup != kNever) {
      if (Find(&ic.tags, ic.lookup)) {
        answer = true;
      } else {
        seen.imiss++;
        ic.miss = ic.lookup;
        ic.requested = false;
      }
      ic.lookup = kNever;
    } else if (ic.miss != kNever) {
      if (!ic.requested) {
        uint64_t last;
        if (Send(&bus, now, &last, false)) {
          ic.requested = true;
          ic.replay_at = last + 2;
        }
      } else if (now == ic.replay_at) {
        Insert(&ic.tags, ic.miss);
        ic.miss = kNever;
        answer = true;
      }
    }
    const bool icache_ready = ic.miss == kNever;
    if (answer) {
      if (stray_target != kNever && cfg.btb)
        target_buffer[stray_target % target_buffer.size()] = stray_target;
      stray_target = kNever;
      if (!drop) have[pending_slot] = true;
      pending = drop = false;
    }

    // ---- IF ----
    bool jump = false, moved = false;
    if (f < n && !wrong_path && now >= fetch_from) {
      const Inst& x = in[f];
      const uint64_t dw = Tagged(x.pc, asid) >> 3;
      const uint64_t page = Tagged(x.pc, asid) >> 12;
      const bool last_dw = (x.pc >> 3 & 0x1ff) == 0x1ff;
      const size_t slot = dw % target_buffer.size();
      const bool hit = cfg.btb && target_buffer[slot] == dw;
      const bool translated = !cfg.mem.tlb || x.priv == 3 ||
                              Find(&tlb, Tagged(x.pc, asid) >> PageShift(x.pc));
      if (!translated && !walk.active) {
        walk = {true, true, x.pc, 2, LeafLevel(x.pc)};
        seen.walks++;
      }
      const bool from_target = hit && !have[0];
      const bool page_ok = hit || checked_page == page;
      const bool held0 = have[0] && !(answer && pending_slot == 0);
      if (from_target) have[0] = true;
      if (translated) checked_page = page;

      const bool crosses = (x.pc & 7) + x.len > 8;
      const int slot_needed = straddle ? 1 : 0;
      bool complete = translated && have[0] && (!crosses || (have[1] && (straddle || (page_ok && !last_dw))));
      const bool enter_straddle = translated && have[0] && crosses && !complete && !straddle;

      // Room in ID after this cycle's issue.
      const int room = cfg.queue + cfg.lanes * cfg.front - int(id.size());
      int given = 0;
      // A guess that leaves the straight line stops the prefetch, as soon as
      // the first half of the instruction is there and whether or not it moves.
      bool taken_seen = translated && have[0] && LooksTaken(pred, x);
      if (complete && !taken_seen && !straddle && page_ok && cfg.lanes > 1 && f + 1 < n &&
          x.cls != kJalr && x.next == x.pc + x.len) {
        const uint64_t end = (in[f + 1].pc + in[f + 1].len - 1) >> 3, base = x.pc >> 3;
        if (end == base || (end == base + 1 && !last_dw && have[1]))
          taken_seen = LooksTaken(pred, in[f + 1]);
      }
      size_t g = f;
      if (complete) {
        // Up to `lanes` instructions; the first one stops at a guess that
        // leaves the straight line or at any indirect jump.
        for (int lane = 0; lane < cfg.lanes && g < n; lane++) {
          const Inst& y = in[g];
          if (lane > 0) {
            if (straddle || !page_ok || y.trap) break;
            const uint64_t end = (y.pc + y.len - 1) >> 3, base = x.pc >> 3;
            if (end > base + 1 || (end == base + 1 && (last_dw || !have[1]))) break;
          }
          if (stall || redirect || given >= room) break;
          guess[g] = Predict(&pred, y);
          given++;
          g++;
          const bool predicted_taken =
              y.cls == kJal || y.ret || (y.cls == kBranch && (guess[g - 1].wrong != y.taken)) ||
              (y.cls == kJalr && cfg.pred.indirect && !guess[g - 1].wrong);
          id.push_back({g - 1, now + 1 + cfg.front});
          if (guess[g - 1].wrong || y.cls == kSystem || (g < n && in[g].trap)) {
            wrong_path = true;
            strays = 0;
            if (y.cls == kBranch && guess[g - 1].wrong) {
              // Fetch goes on at the wrong address until EX notices.
              strays = 3;
              stray = dw + 1 + (have[1] || (pending && !drop && pending_slot == 1));
              if (!y.taken) {
                stray = Tagged(y.pc + BranchOffset(y.insn), asid) >> 3;
                if (target_buffer[stray % target_buffer.size()] == stray) stray++;
                else stray_target = stray;
              }
            }
            break;
          }
          if (predicted_taken) {
            jump = true;
            break;
          }
          if (y.cls == kJalr) break;
        }
      }
      if (at_target && !hit && have[0] && page_ok && translated && cfg.btb) target_buffer[slot] = dw;

      // Requests, from what was known at the start of the cycle.
      const bool need_held = slot_needed ? have[1] && !(answer && pending_slot == 1) : held0 || from_target;
      const bool covered = need_held || (pending && !drop && pending_slot == slot_needed) ||
                           (answer && !drop && pending_slot == slot_needed && have[slot_needed]);
      const bool ahead_free = !have[1] && !(pending && !drop && pending_slot == 1);
      bool request = false;
      int request_slot = 0;
      if (translated && icache_ready && !pending) {
        if (!covered) {
          request = true;
          request_slot = slot_needed;
        } else if (!straddle && ahead_free && !last_dw && page_ok && !taken_seen) {
          request = true;
          request_slot = 1;
        }
      }
      if (request) {
        ic.lookup = (dw + request_slot) >> (kLineShift - 3);
        pending = true;
        drop = false;
        pending_slot = request_slot;
      }

      if (given > 0) {
        straddle = false;
        moved = !jump && !wrong_path && g < n && Tagged(in[g].pc, asid) >> 3 != dw;
        f = g;
      } else if (enter_straddle && !stall && !redirect && room > 0) {
        straddle = true;
      }
      if (jump || wrong_path) {
        have[0] = have[1] = false;
        if (pending) drop = true;
        at_target = true;
        straddle = false;
        fetch_from = now + 1;
      } else if (moved) {
        have[0] = have[1];
        have[1] = false;
        if (pending) {
          if (pending_slot == 1) pending_slot = 0;
          else drop = true;
        }
        at_target = false;
      }
    }
    else if (wrong_path && strays > 0 && now >= fetch_from && icache_ready && !pending) {
      ic.lookup = stray++ >> (kLineShift - 3);
      strays--;
      pending = drop = true;
    }
    if (redirect) {
      if (p == trap_p) trap_p = kNever;
      if (p == redirect_p) redirect_p = kNever;
      if (trap_p == kNever && redirect_p == kNever) {
        wrong_path = false;
        fetch_from = now + 1;
        at_target = true;
      }
    }
    if (!stall) {
      p++;
      mem_done = kNever;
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
