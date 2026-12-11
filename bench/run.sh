#!/usr/bin/env bash
# Builds both implementations and runs each workload RUNS times, alternating
# SuperJ (default and inlined builds) and Rust, pinned to one core. Prints the median ns/op and the median
# cycles/op and instructions/op (perf stat, user space) for each.
#   bench/run.sh [runs] [core]
set -euo pipefail
cd "$(dirname "$0")/.."
RUNS=${1:-7}
CORE=${2:-2}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

superj build --release >/dev/null
(cd bench/rust && RUSTFLAGS="-C target-cpu=native" cargo build --release -q)

# Same sources, but clang's inliner budget raised so matchOrder is inlined into
# the benchmark loops, as Rust's #[inline(always)] does. SuperJ has no inline
# hint and `linkerFlags` does not reach the IR compile, so a clang wrapper is
# passed with --clang-path. 1500 inlined the slot layout; the per-field
# arrays make matchOrder larger and need 3000.
INLINE=${SJ_INLINE_THRESHOLD:-3000}
printf '#!/bin/sh\nexec clang "$@" -mllvm -inline-threshold=%s\n' "$INLINE" > "$TMP/clang"
chmod +x "$TMP/clang"
# superj looks for llvm-link beside --clang-path (to inline the SDK's bitcode)
ln -s "$(command -v llvm-link || ls /usr/lib/llvm*/bin/llvm-link | sort -V | tail -1)" "$TMP/llvm-link"
mkdir -p target/inline
superj compile src/wirematching/*.sj --sdk-path "${SJ_HOME:-$HOME/superj}/sdk" --link \
    --simd avx2 --target-cpu native --clang-path "$TMP/clang" \
    --output target/inline/wirematching 2>&1 | grep -v 'argument unused' || true

SJ=./target/release/wirematching
SJI=./target/inline/wirematching
RS=./bench/rust/target/release/wire-matching-bench

median() { sort -g | awk '{a[NR]=$1} END {print a[int((NR+1)/2)]}'; }

one() {  # bin workload ops -> "ns cyc ins check"
    perf stat -x, -e cycles,instructions taskset -c "$CORE" "$1" "$2" "$3" 2>&1 |
    awk -F, -v n="$3" '
        /ops=/          { split($0, f, " ");
                          for (i in f) { if (f[i] ~ /^ns\/op=/) ns = substr(f[i], 7);
                                         if (f[i] ~ /^check=/) ck = substr(f[i], 7) } }
        /,cycles/       { cyc = $1 / n }
        /,instructions/ { ins = $1 / n }
        END             { printf "%s %.2f %.1f %s\n", ns, cyc, ins, ck }'
}

printf "%-18s %-10s %10s %10s %10s  %s\n" workload impl ns/op cyc/op ins/op checksum
for spec in "pingpong 40000000 pingpong" "mixed 20000000 mixed" "pingpong-noinline 40000000 -"; do
    set -- $spec
    w=$1; n=$2; sjw=$3
    : > "$TMP/sj"; : > "$TMP/sji"; : > "$TMP/rs"
    for _ in $(seq "$RUNS"); do
        if [ "$sjw" != - ]; then
            one "$SJ" "$sjw" "$n" >> "$TMP/sj"
            one "$SJI" "$sjw" "$n" >> "$TMP/sji"
        fi
        one "$RS" "$w" "$n" >> "$TMP/rs"
    done
    for impl in sj sji rs; do
        f=$TMP/$impl
        [ -s "$f" ] || continue
        ns=$(cut -d' ' -f1 "$f" | median); cyc=$(cut -d' ' -f2 "$f" | median)
        ins=$(cut -d' ' -f3 "$f" | median); ck=$(cut -d' ' -f4 "$f" | sort -u | tr '\n' ' ')
        case $impl in sj) name=SuperJ ;; sji) name=SuperJ-inl ;; *) name=Rust ;; esac
        printf "%-18s %-10s %10s %10s %10s  %s\n" "$w" "$name" "$ns" "$cyc" "$ins" "$ck"
    done
done
