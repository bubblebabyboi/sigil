/* Five small programs that behave differently from CoreMark (README.md):
 * branches that depend on the data, chains of loads, indirect jumps. One
 * measured region each. Every result is checked against something other
 * than the measured code. */
#include "slop.h"

#ifndef PROGRAMS_ITERATIONS
#define PROGRAMS_ITERATIONS 4
#endif
/* 1: all data fits in the L1 caches. 24: 10 to 20 times more than fits. */
#ifndef PROGRAMS_SCALE
#define PROGRAMS_SCALE 1
#endif
#define R PROGRAMS_ITERATIONS

static uint64_t rng = 88172645463325252ull;
static uint64_t next_random(void) {
  rng ^= rng << 13;
  rng ^= rng >> 7;
  rng ^= rng << 17;
  return rng;
}

/* ---- 1: quicksort ------------------------------------------------- */
#define SORT_N (1500 * PROGRAMS_SCALE)
static int sort_in[SORT_N], sort_v[SORT_N];

static __attribute__((noinline)) void quicksort(int *l, int *r) {
  while (l < r) {
    int pivot = l[(r - l) / 2], *i = l, *j = r;
    while (i <= j) {
      while (*i < pivot) i++;
      while (*j > pivot) j--;
      if (i <= j) {
        int t = *i;
        *i++ = *j;
        *j-- = t;
      }
    }
    if (j - l < r - i) {
      quicksort(l, j);
      l = i;
    } else {
      quicksort(i, r);
      r = j;
    }
  }
}

static void run_sort(void) {
  uint64_t sum = 0;
  for (int i = 0; i < SORT_N; i++) sum += (uint32_t)(sort_in[i] = (int)next_random());
  slop_perf_begin_id(1);
  for (int k = 0; k < R; k++) {
    for (int i = 0; i < SORT_N; i++) sort_v[i] = sort_in[(i + k * 7) % SORT_N];
    quicksort(sort_v, sort_v + SORT_N - 1);
  }
  slop_perf_end_id(1);
  for (int i = 0; i < SORT_N; i++) {
    SLOP_CHECK(i == 0 || sort_v[i - 1] <= sort_v[i]);
    sum -= (uint32_t)sort_v[i];
  }
  SLOP_CHECK(sum == 0);
}

/* ---- 2: search in a binary tree ----------------------------------- */
#define TREE_N (300 * PROGRAMS_SCALE)
#define TREE_LOOKUPS 2000
typedef struct node {
  struct node *l, *r;
  uint64_t key, value;
} node_t;
static node_t tree[TREE_N], *root;

static __attribute__((noinline)) const node_t *tree_find(uint64_t key) {
  const node_t *p = root;
  while (p && p->key != key) p = key < p->key ? p->l : p->r;
  return p;
}

static void run_tree(void) {
  for (int i = 0; i < TREE_N; i++) {
    node_t **p = &root;
    tree[i].key = next_random() >> 8;
    tree[i].value = (uint64_t)i;
    while (*p) p = tree[i].key < (*p)->key ? &(*p)->l : &(*p)->r;
    *p = &tree[i];
  }
  uint64_t sum = 0, want = 0, at = 1;
  slop_perf_begin_id(2);
  for (int j = 0; j < R * TREE_LOOKUPS; j++) {
    at = at * 6364136223846793005u + 1442695040888963407u;
    const node_t *p = tree_find(tree[(at >> 33) % TREE_N].key);
    sum += p ? p->value : ~0u;
  }
  slop_perf_end_id(2);
  at = 1;
  for (int j = 0; j < R * TREE_LOOKUPS; j++) {
    at = at * 6364136223846793005u + 1442695040888963407u;
    want += (at >> 33) % TREE_N;
  }
  SLOP_CHECK(sum == want);
}

/* ---- 3: bytecode interpreter --------------------------------------- */
enum { OP_PUSH, OP_GET, OP_SET, OP_ADD, OP_MUL, OP_SHR, OP_ANDI, OP_JZ, OP_JMP, OP_LT, OP_HALT };
/* total = 0; for (n = 1; n < limit; n++)
 *   for (x = n; x != 1; total++) x = x is odd ? 3 * x + 1 : x / 2; */
static const uint8_t code[] = {
    OP_PUSH, 1, OP_SET, 0,                                     /*  0: n = 1 */
    OP_GET, 0, OP_GET, 3, OP_LT, OP_JZ, 60,                    /*  4: n < limit? */
    OP_GET, 0, OP_SET, 1,                                      /* 11: x = n */
    OP_GET, 1, OP_PUSH, 0xff, OP_ADD, OP_JZ, 51,               /* 15: x + (-1) == 0? */
    OP_GET, 2, OP_PUSH, 1, OP_ADD, OP_SET, 2,                  /* 22: total++ */
    OP_GET, 1, OP_ANDI, 1, OP_JZ, 44,                          /* 29: odd? */
    OP_GET, 1, OP_PUSH, 3, OP_MUL, OP_JMP, 46,                 /* 35: 3 * x ... */
    OP_HALT, OP_HALT,                                          /* 42 */
    OP_JMP, 61,                                                /* 44: even */
    OP_PUSH, 1, OP_ADD, OP_JMP, 65,                            /* 46: ... + 1 */
    OP_GET, 0, OP_PUSH, 1, OP_ADD, OP_SET, 0, OP_JMP, 4,       /* 51: n++ */
    OP_HALT,                                                   /* 60 */
    OP_GET, 1, OP_SHR, 1,                                      /* 61: x / 2 */
    OP_SET, 1, OP_JMP, 15,                                     /* 65: x = ... */
};

static __attribute__((noinline)) int64_t interpret(int64_t limit) {
  int64_t var[4] = {0, 0, 0, limit}, stack[16], *sp = stack;
  const uint8_t *pc = code;
  for (;;) {
    switch (*pc++) {
      case OP_PUSH: *sp++ = (int8_t)*pc++; break;
      case OP_GET: *sp++ = var[*pc++]; break;
      case OP_SET: var[*pc++] = *--sp; break;
      case OP_ADD: sp--; sp[-1] += sp[0]; break;
      case OP_MUL: sp--; sp[-1] *= sp[0]; break;
      case OP_SHR: sp[-1] >>= *pc++; break;
      case OP_ANDI: sp[-1] &= *pc++; break;
      case OP_LT: sp--; sp[-1] = sp[-1] < sp[0]; break;
      case OP_JZ: pc = *--sp == 0 ? code + *pc : pc + 1; break;
      case OP_JMP: pc = code + *pc; break;
      default: return var[2];
    }
  }
}

static void run_interpreter(void) {
  int64_t got = 0, want = 0;
  slop_perf_begin_id(3);
  got = interpret(40 * R);
  slop_perf_end_id(3);
  for (int64_t n = 1; n < 40 * R; n++)
    for (int64_t x = n; x != 1; want++) x = x & 1 ? 3 * x + 1 : x / 2;
  SLOP_CHECK(got == want);
}

/* ---- 4: compression (byte-wise LZ77) ------------------------------- */
#define LZ_N (6000 * PROGRAMS_SCALE)
static uint8_t text[LZ_N + 16], packed[LZ_N + LZ_N / 8 + 16], unpacked[LZ_N + 256];
static uint32_t lz_seen[1024];

/* Literals below 128 stand for themselves; 128 | length, then the
 * distance in two bytes, for a match. */
static __attribute__((noinline)) int compress(const uint8_t *in, int n, uint8_t *out) {
  int i = 0, o = 0;
  while (i < n) {
    uint32_t v = in[i] | (uint32_t)in[i + 1] << 8 | (uint32_t)in[i + 2] << 16;
    uint32_t h = (v * 2654435761u) >> 22;
    int m = (int)lz_seen[h] - 1, len = 0;
    lz_seen[h] = (uint32_t)i + 1;
    if (m >= 0 && i - m < 65536)
      while (len < 100 && i + len < n && in[m + len] == in[i + len]) len++;
    if (len >= 4) {
      out[o++] = (uint8_t)(128 | len);
      out[o++] = (uint8_t)(i - m);
      out[o++] = (uint8_t)((i - m) >> 8);
      i += len;
    } else {
      out[o++] = in[i++];
    }
  }
  return o;
}

static void run_compress(void) {
  static const char *const words[] = {"the ", "core ", "window ", "loads ", "a ", "branch ",
                                      "of ", "and ", "stores\n", "fetch ", "cache ", "is "};
  int n = 0, size = 0;
  while (n < LZ_N) {
    const char *w = words[(next_random() >> 5) % 12];
    while (*w && n < LZ_N) text[n++] = (uint8_t)*w++;
    if ((next_random() & 15) == 0 && n < LZ_N) text[n++] = (uint8_t)('0' + (next_random() >> 9) % 10);
  }
  slop_perf_begin_id(4);
  for (int k = 0; k < R; k++) {
    for (int i = 0; i < 1024; i++) lz_seen[i] = 0;
    size = compress(text, LZ_N, packed);
  }
  slop_perf_end_id(4);
  n = 0;
  for (int i = 0; i < size;) {
    if (packed[i] < 128) {
      unpacked[n++] = packed[i++];
      continue;
    }
    int len = packed[i] & 127, back = packed[i + 1] | packed[i + 2] << 8;
    for (int k = 0; k < len; k++, n++) unpacked[n] = unpacked[n - back];
    i += 3;
  }
  SLOP_CHECK(n == LZ_N && size < LZ_N);
  for (int i = 0; i < LZ_N; i++) SLOP_CHECK(unpacked[i] == text[i]);
}

/* ---- 5: hash table with linear probing ----------------------------- */
#if PROGRAMS_SCALE == 1
#define HASH_BITS 10
#else
#define HASH_BITS 15
#endif
#define HASH_N (1 << HASH_BITS)
#define HASH_KEYS (HASH_N * 7 / 10)
static uint64_t table[HASH_N], keys[HASH_KEYS];

static __attribute__((noinline)) int hash_insert(uint64_t key) {
  uint32_t p = (uint32_t)((key * 0x9E3779B97F4A7C15ull) >> (64 - HASH_BITS));
  while (table[p] && table[p] != key) p = (p + 1) & (HASH_N - 1);
  int added = table[p] == 0;
  table[p] = key;
  return added;
}

static void run_hash(void) {
  int added = 0, used = 0;
  for (int i = 0; i < HASH_KEYS; i++) keys[i] = next_random() | 1;
  slop_perf_begin_id(5);
  for (int k = 0; k < R; k++) {
    for (int i = 0; i < HASH_N; i++) table[i] = 0;
    added = 0;
    for (int i = 0; i < HASH_KEYS; i++) added += hash_insert(keys[i]);
  }
  slop_perf_end_id(5);
  for (int i = 0; i < HASH_N; i++) used += table[i] != 0;
  SLOP_CHECK(added == HASH_KEYS && used == HASH_KEYS);
}

int main(void) {
  run_sort();
  run_tree();
  run_interpreter();
  run_compress();
  run_hash();
  slop_printf("PROGRAMS CHECK OK programs=5 iterations=%d\n", R);
  return 0;
}
