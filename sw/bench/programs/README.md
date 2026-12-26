# Five small programs

CoreMark hardly misses a cache and its branches are easy to learn. These
programs are different, so a change that only helps CoreMark shows up:

| Region | Program | What is hard about it |
|---:|---|---|
| 1 | quicksort of random numbers | branches that depend on the data |
| 2 | search in a binary tree | every load needs the one before it, random branches |
| 3 | bytecode interpreter (Collatz steps) | one indirect jump per bytecode |
| 4 | compression, byte-wise LZ77 | short loops of unknown length |
| 5 | hash table with linear probing | loads and stores all over the table |

Every result is checked: sorted and with the same sum, values found by
index, step count from plain C, unpacked text equal to the original,
number of keys in the table.

```sh
make -C sim perf BENCHES=programs
```

Variants: `scalar` has data that fits in the L1 caches, `large`
(`PROGRAMS_SCALE=24`) 10 to 20 times more than fits, except for the
interpreter, which needs almost none. The core model replays both
([`docs/CORE_MODEL.md`](../../../docs/CORE_MODEL.md)).
