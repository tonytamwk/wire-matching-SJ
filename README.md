# wire-matching (SuperJ port)

A SuperJ port of `wire/wire-matching`: the single-symbol price-level matching
engine (FIFO order queues per price, free-list order slots with 16-bit ABA
generations, best bid/ask tracking with rescans), with its tests, plus a
benchmark harness mirrored in Rust so the two can be compared directly.

## Build and run

Built and measured with SuperJ 1.3.11984.

```bash
superj test                                   # 7 unit tests
superj build --release                        # -> target/release/wirematching
./target/release/wirematching pingpong        # 40M ops
./target/release/wirematching mixed           # 20M ops
bench/run.sh [runs=7] [core=2]                # SuperJ vs Rust, medians
```

`bench/rust` is a separate cargo crate that depends on the original
`../wire/wire-matching` by path (nothing in `wire/` is modified). It is built
with the `wire` workspace's release profile (fat LTO, one codegen unit) and
`-C target-cpu=native`.

## Layout

| File | Ported from |
|---|---|
| `MatchingEngine.sj` | `wire-matching/src/lib.rs` |
| `MatchResult.sj`, `MarketEvent.sj`, `Bbo.sj`, `Side.sj`, `EventKind.sj` | `wire-matching` / `wire-exchange` `order.rs`, `lob.rs` (`Bbo`) |
| `test/.../MatchingEngineTest.sj` | the 4 behavioural tests in `lib.rs`, plus 3 new ones (mid-queue cancel, best-ask rescan, generation wrap) |
| `Bench.sj`, `bench/rust/src/main.rs` | new; `pingpong` is the matching workload of `wire-echo/src/bin/v9_benchmark.rs` |

## Differences from the Rust version

- **Storage**: flat primitive arrays instead of `#[repr(C)]` structs —
  `int[4]` per order slot (16 B, as in Rust) and `long[4]` per price level
  (32 B, as in Rust). The level's `active` flag is not stored: in the Rust
  engine it always equals `order_count != 0`.
- **No unsigned ints**: prices are `int`, `NO_ASK = Integer.MAX_VALUE` replaces
  the `u32::MAX` sentinel, `NULL_IDX` is `-1`, generations are masked to 16 bits.
- **Results are caller-owned**: `matchOrder(..., MatchResult out)` fills a
  reused object instead of returning an 80-byte struct by value, so the hot path
  allocates nothing.
- Matching semantics are unchanged (one fill against the head of the best
  level, remainder rests). The two benchmarks hash every result field, every
  cancel outcome and the final BBO, and both languages print the same checksum.
- **`slot_alignment`** test not ported (no struct layout to assert).

## Benchmarks

AMD Ryzen AI 7 PRO 350, pinned with `taskset -c 2`, median of 7 runs,
alternating SuperJ and Rust. Cycles and instructions are from `perf stat`.

`SuperJ` is `superj build --release`. `SuperJ-inl` is the same source compiled
with clang's inline threshold raised to 1500 (see below), so `matchOrder` is
inlined into the benchmark loops like Rust's `#[inline(always)]` `match_order`.

| workload | impl | ns/op | cycles/op | instr/op |
|---|---|---:|---:|---:|
| pingpong | SuperJ | 10.92 | 21.8 | 137.9 |
| pingpong | SuperJ-inl | 4.35 | 8.8 | 47.7 |
| pingpong | Rust | 3.58 | 7.2 | 47.3 |
| pingpong, Rust behind `#[inline(never)]` | Rust | 7.03 | 14.0 | 72.7 |
| mixed | SuperJ | 58.57 | 116.8 | 264.3 |
| mixed | SuperJ-inl | 53.24 | 106.3 | 223.2 |
| mixed | Rust | 51.17 | 101.9 | 182.7 |

This laptop's clock moves a lot between runs, so ns/op can shift by about 30%;
compare cycles/op and instr/op.

- **Default build: Rust is about 3× faster on pingpong and about 1.15× on mixed.**
- **Inlined build: Rust is 1.22× faster on pingpong and 1.04× on mixed.**

**pingpong** (from v9_benchmark) sells 100 and then buys 100 at one price, so
every buy fully fills the single resting order. The work per op is a few dozen
instructions, and each call reads what the previous one just wrote. Whether the
call is inlined decides the result:

- Inlined into the loop (Rust, and SuperJ-inl), LLVM can see the engine, the
  result object and the constant price together, and keeps values in registers
  between the sell and the buy.
- Behind a call, Rust nearly doubles (7.2 → 14.0 cycles). SuperJ at the default
  threshold pays the same, plus its null checks and saved registers.
- Inlined, SuperJ runs the same 48 instructions per op as Rust. The remaining
  1.5 cycles/op (8.8 vs 7.2) were not investigated.

**mixed** sends random limit orders over a 64-tick band, with 1-in-4 random
cancels and a FIFO that cancels the oldest of the last 4096 resting orders.
That gives partial fills, queues about 60 deep, mid-queue cancel walks and
best-price rescans. Cache misses and branches dominate, so inlining matters
less here.

### Getting `matchOrder` inlined

SuperJ has no inline hint (the annotation set is closed). SuperJ always
compiles at `-O3`, where clang's inline threshold is 250 (225 is LLVM's
built-in default, used at `-O2`). The units are about 5 per IR instruction, so
that admits a callee of roughly 50 instructions, and the ~140-instruction
`matchOrder` stays out of line. Things
that did not work:

- **A fast-path split.** The common cases (rest an order; fill the head order)
  went in a small `matchOrder`, and everything else in `matchSlow`. It was
  still about 400 lines of IR, with a null-check-and-throw block per array and
  field access, so it was not inlined. It ran 25.5 cycles/op, slower than the
  flat method. Not kept.
- **`linkerFlags = { "-mllvm", "-inline-threshold=…" }`** in `Build.sj`. These
  reach only the final link, not the clang step that compiles the IR, and clang
  warns that the argument is unused.

What worked: `superj compile --clang-path` pointing at a wrapper that appends
`-mllvm -inline-threshold=N`. `bench/run.sh` builds `target/inline/wirematching`
this way. `superj` looks for `llvm-link` beside `--clang-path`, so the script
links it into the wrapper's directory; without it the SDK's bitcode is not
inlined. The threshold applies to the whole program. 1000 is not enough; 1500
and up inline `matchOrder`, and the binary came out 8 KB smaller (159 KB vs
167 KB).

### What the SuperJ port needed to get here

The straight port ran pingpong at about 14 ns/op (196 instr/op, ~25–27
cycles/op).

1. **Store-forwarding stall.** With `totalShares` and `orderCount` adjacent,
   LLVM combined their updates into one 16-byte vector load+store. The previous
   call had written them as two 8-byte stores, and those can't be forwarded
   into a 16-byte load; `perf` put 74% of samples on it. Separating the two
   fields (layout `{total, head, count, tail}`) removed the vector merge, but
   **the time did not change**: the loop is one long chain of memory
   dependencies, and the stall just moved to the next link. Kept because it is
   still the cleaner code.
2. **Fields read once, written once** (25 → 21.5 cycles/op, the largest single win). `matchNumber++` compiled to a memory
   increment and then a reload, because stores through the result object might
   alias the engine. Splitting `matchOrder` into helpers had the same effect.
   The final `matchOrder` is one flat method that holds arrays and hot fields
   in locals (about −15% cycles).
3. **`@NoBoundsCheck` on the hot methods**: −12% cycles on pingpong, −8% on
   mixed. This mirrors the Rust engine's unchecked pointer access. Every index
   is a masked price, a free-list order id, or (in `cancelOrder`) range-checked
   first. Deleting the annotations gives the fully checked build.
4. **Compiler issue found**: on 1.3.11984 a `static final int` initialised with
   `-1`, `Integer.MAX_VALUE` or `A - 1` compiles to a mutable global set in the
   class initialiser, not an LLVM constant, so every use is a load. Plain
   literals (`1`, `0xFFFF`) are folded. The engine spells its constants as hex
   literals to work around it. Reproducer and report:
   `../superj-repro-static-final-fold/`.
