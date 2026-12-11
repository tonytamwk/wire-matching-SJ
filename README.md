# wire-matching (SuperJ port)

A SuperJ port of [`wire-matching`](https://github.com/tonytamwk/wire/tree/main/wire-matching): the single-symbol price-level matching
engine (FIFO order queues per price, free-list order slots with 16-bit ABA
generations, best bid/ask tracking with rescans), with its tests, plus a
benchmark harness mirrored in Rust so the two can be compared directly.

## Build and run

Requires SuperJ 1.3.11995 or later (see the constant-folding note below);
measured on 1.3.12002.

```bash
superj test                                   # 7 unit tests
superj build --release                        # -> target/release/wirematching
./target/release/wirematching pingpong        # 40M ops
./target/release/wirematching mixed           # 20M ops
bench/run.sh [runs=7] [core=2]                # SuperJ vs Rust, medians
```

`bench/run.sh` also needs a Rust toolchain (`cargo`), `perf` (with
permission to count user-space cycles and instructions), `taskset`
(util-linux), and `clang` plus `llvm-link` on the `PATH` or under
`/usr/lib/llvm*/bin`. It finds the SuperJ SDK at `$SJ_HOME/sdk`, defaulting to
`~/superj/sdk`; set `SJ_HOME` if SuperJ is installed elsewhere.
`SJ_INLINE_THRESHOLD` overrides the inline threshold (default 3000).

`bench/rust` is a separate cargo crate that depends on the original
`wire-matching` and `wire-exchange` crates from
[tonytamwk/wire](https://github.com/tonytamwk/wire), pinned by git revision
(cargo fetches them; no local checkout needed). It is built
with the `wire` workspace's release profile (fat LTO, one codegen unit) and
`-C target-cpu=native`.

## Layout

| File | Ported from |
|---|---|
| `MatchingEngine.sj` | `wire-matching/src/lib.rs` |
| `MatchResult.sj`, `MarketEvent.sj`, `Bbo.sj`, `Side.sj`, `EventKind.sj` | `wire-matching` / `wire-exchange` `order.rs`, `lob.rs` (`Bbo`) |
| `test/.../MatchingEngineTest.sj` | the 4 behavioural tests in `lib.rs`, plus 3 new ones (mid-queue cancel, best-ask rescan, generation wrap) |
| `Bench.sj`, `bench/rust/src/main.rs` | new; `pingpong` is the matching workload of [`wire-echo/src/bin/v9_benchmark.rs`](https://github.com/tonytamwk/wire/blob/main/wire-echo/src/bin/v9_benchmark.rs) |

## Differences from the Rust version

- **Storage**: flat primitive arrays instead of `#[repr(C)]` structs. Orders
  use one `int[]` per field (`orderPrice`, `orderShares`, `orderNext`,
  `orderMeta`) indexed by order id, rather than a 16-byte slot; see
  "Order storage" below for why. Price levels are `long[4]` per level (32 B, as
  in Rust). The level's `active` flag is not stored: in the Rust engine it
  always equals `order_count != 0`.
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
with clang's inline threshold raised to 3000 (see below), so `matchOrder` is
inlined into the benchmark loops like Rust's `#[inline(always)]` `match_order`.

| workload | impl | ns/op | cycles/op | instr/op |
|---|---|---:|---:|---:|
| pingpong | SuperJ | 11.22 | 22.4 | 136.9 |
| pingpong | SuperJ-inl | 3.75 | 7.6 | 47.2 |
| pingpong | Rust | 3.53 | 7.1 | 47.3 |
| pingpong, Rust behind `#[inline(never)]` | Rust | 6.61 | 13.2 | 72.7 |
| mixed | SuperJ | 59.29 | 117.5 | 265.3 |
| mixed | SuperJ-inl | 49.38 | 98.0 | 211.5 |
| mixed | Rust | 51.09 | 101.1 | 182.7 |

This laptop's clock moves a lot between runs, so ns/op can shift by about 30%;
compare cycles/op and instr/op.

- **Default build: Rust is about 3.2× faster on pingpong and 1.16× on mixed.**
- **Inlined build: Rust is 1.07× faster on pingpong; SuperJ is 1.03× faster on mixed.**

Re-measured after upgrading from 1.3.11984 to 1.3.12002: within noise of the
earlier numbers, and the inlined hot loop is instruction-for-instruction the
same.

**pingpong** (from v9_benchmark) sells 100 and then buys 100 at one price, so
every buy fully fills the single resting order. The work per op is a few dozen
instructions, and each call reads what the previous one just wrote. Whether the
call is inlined decides the result:

- Inlined into the loop (Rust, and SuperJ-inl), LLVM can see the engine, the
  result object and the constant price together, and keeps values in registers
  between the sell and the buy.
- Behind a call, Rust nearly doubles (7.2 → 13.3 cycles). SuperJ at the default
  threshold pays the same, plus its null checks and saved registers.
- Inlined, SuperJ runs the same 47 instructions per op as Rust and is within
  0.5 cycles/op (7.6 vs 7.1). That last 0.5 was not attributed.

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
inlined. The threshold applies to the whole program. With the earlier slot
layout, 1500 was enough (1000 was not) and the binary came out 8 KB smaller;
the per-field arrays make `matchOrder` larger, and it needs 3000.

### Order storage: one array per field

With orders stored as 16-byte slots (`int[MAX_ORDERS * 4]`, field `f` of order
`o` at `[o * 4 + f]`), the inlined build ran pingpong at 8.85 cycles/op against
Rust's 7.2, with the same instruction count. AMD IBS sampling (per-op
dispatch-to-completion latency) showed SuperJ's ALU ops waiting 14.5 cycles on
average against Rust's 6.2: they were the address computations between
dependent loads, sitting on the memory chain that bounds this loop.

The cause is integer semantics. SuperJ `int` arithmetic wraps, so the IR has no
`nsw` flags (28 `add i32`, 5 `mul i32`, none `nsw`; 34 `sext` in
`matchOrder`). `o * 4 + 3` therefore cannot be rewritten as a base plus a
constant displacement, and every field access paid its own 32-bit add and sign
extension. Rust indexes with `usize` and struct field offsets: one base
register per order, every field at a fixed displacement, no sign extensions.

Storing each field in its own array, indexed by the id itself, halved the sign
extensions in the hot function (61 → 31) and cut ALU wait to 12.0 cycles.
Inlined: pingpong 8.85 → 7.72 cycles/op, mixed 106.4 → 98.7. In the default
(non-inlined) build it is slightly slower (21.8 → 23.4 on pingpong), because
`matchOrder` grows and every access is to one of more arrays. It was kept
because the inlined build is the one that matches how Rust compiles.

Two other changes were tried first and made things worse: masking ids with
`& 0xFFFF` to prove them non-negative (10.65 cycles/op; it removes the sign
extension but keeps the per-field add), and moving generations to their own
array (9.4 cycles/op).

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
4. **Compiler issue found, fixed upstream**: on 1.3.11984 a `static final int`
   initialised with `-1`, `Integer.MAX_VALUE` or `A - 1` compiled to a mutable
   global set in the class initialiser, not an LLVM constant, so every use was
   a load. The engine worked around it with hex literals. Fixed in 1.3.11995;
   the engine now spells its constants naturally (`-1`,
   `PRICE_SLOTS - 1`, `1 << 24`), and the hot loop compiles to the same
   instructions as the hex-literal version.

## License

MIT, see [LICENSE](LICENSE). Ported from [tonytamwk/wire](https://github.com/tonytamwk/wire) (MIT, Copyright (c) 2025 Wasif).
