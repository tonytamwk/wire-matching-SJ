//! Mirror of wire-matching-SJ/src/wirematching/Bench.sj. Same workloads, same RNG,
//! same checksum, so the two implementations can be compared line for line.
use std::hint::black_box;
use std::time::Instant;

use wire_exchange::order::Side;
use wire_matching::{MatchResult, MatchingEngine, NULL_IDX};

const RING: usize = 4096;

struct Rng(u64);
impl Rng {
    #[inline(always)]
    fn next(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        self.0 = x;
        x.wrapping_mul(0x2545F4914F6CDD1D)
    }
}

#[inline(always)]
fn mix(h: u64, v: u64) -> u64 { h.wrapping_mul(31).wrapping_add(v) }

/// Opaque call boundary: the engine is not inlined into the benchmark loop,
/// which is how the SuperJ build calls it.
#[inline(never)]
fn match_noinline(e: &mut MatchingEngine, price: u32, shares: u32, side: Side, ts: u64) -> MatchResult {
    e.match_order(price, shares, side, ts)
}

fn pingpong_noinline(ops: u64) {
    let mut engine = MatchingEngine::new(*b"AAPL    ");
    for i in 0..100_000u64 {
        let s = if (i & 1) == 0 { Side::Sell } else { Side::Buy };
        black_box(match_noinline(&mut engine, 18000, 100, s, 1000 + i));
    }
    let mut fills = 0u64;
    let mut filled = 0u64;
    let t0 = Instant::now();
    for i in 0..ops / 2 {
        let ts = 1000 + i * 2;
        let r0 = match_noinline(&mut engine, 18000, 100, Side::Sell, ts);
        filled += r0.fill.shares as u64;
        let r1 = match_noinline(&mut engine, 18000, 100, Side::Buy, ts + 1);
        fills += r1.fill_count as u64;
        filled += r1.fill.shares as u64;
    }
    let ns = t0.elapsed().as_nanos() as u64;
    report("pingpong-noinline", ops, ns, mix(fills, filled));
    assert_eq!(fills, ops / 2);
}

fn pingpong(ops: u64) {
    let mut engine = MatchingEngine::new(*b"AAPL    ");
    for i in 0..100_000u64 {
        let s = if (i & 1) == 0 { Side::Sell } else { Side::Buy };
        black_box(engine.match_order(18000, 100, s, 1000 + i));
    }
    let mut fills = 0u64;
    let mut filled = 0u64;
    let t0 = Instant::now();
    for i in 0..ops / 2 {
        let ts = 1000 + i * 2;
        let r0 = engine.match_order(18000, 100, Side::Sell, ts);
        filled += r0.fill.shares as u64;
        let r1 = engine.match_order(18000, 100, Side::Buy, ts + 1);
        fills += r1.fill_count as u64;
        filled += r1.fill.shares as u64;
    }
    let ns = t0.elapsed().as_nanos() as u64;
    report("pingpong", ops, ns, mix(fills, filled));
    assert_eq!(fills, ops / 2);
}

fn mixed(ops: u64) {
    let mut engine = MatchingEngine::new(*b"AAPL    ");
    let mut ring_id = [NULL_IDX; RING];
    let mut ring_gen = [0u16; RING];
    let mut head = 0u64;
    let mut rng = Rng(0x9E3779B97F4A7C15);
    let mut h = 0u64;
    let t0 = Instant::now();
    for i in 0..ops {
        let x = rng.next();
        if (x & 3) == 0 {
            let k = ((x >> 8) as usize) & (RING - 1);
            let ok = engine.cancel_order(ring_id[k], ring_gen[k]);
            h = mix(h, ok as u64);
            continue;
        }
        let side = if ((x >> 2) & 1) == 0 { Side::Buy } else { Side::Sell };
        let off = ((x >> 16) & 63) as i32 - 32;
        let price = if matches!(side, Side::Buy) { 18000 + off } else { 18000 - off } as u32;
        let shares = 1 + ((x >> 32) & 511) as u32;
        let r = engine.match_order(price, shares, side, i);
        h = mix(h, r.fill_count as u64);
        h = mix(h, r.fill.price as u64);
        h = mix(h, r.fill.shares as u64);
        h = mix(h, r.fill.order_id);
        h = mix(h, r.fill.match_number);
        h = mix(h, r.resting_order_id as u64);
        h = mix(h, r.resting_generation as u64);
        if r.resting_order_id != NULL_IDX {
            let k = (head as usize) & (RING - 1);
            if ring_id[k] != NULL_IDX {
                let ok = engine.cancel_order(ring_id[k], ring_gen[k]);
                h = mix(h, ok as u64);
            }
            ring_id[k] = r.resting_order_id;
            ring_gen[k] = r.resting_generation;
            head += 1;
        }
    }
    let ns = t0.elapsed().as_nanos() as u64;
    let b = engine.bbo();
    h = mix(h, b.bid_price as u64);
    h = mix(h, b.bid_shares);
    h = mix(h, b.ask_price as u64);
    h = mix(h, b.ask_shares);
    report("mixed", ops, ns, h);
}

fn report(name: &str, ops: u64, ns: u64, check: u64) {
    println!("{:<9} ops={} ns/op={:.3} Mops/s={:.1} check={:016x}",
        name, ops, ns as f64 / ops as f64, ops as f64 * 1000.0 / ns as f64, check);
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let cmd = args.get(1).map(String::as_str).unwrap_or("");
    let n = args.get(2).map(|s| s.parse::<u64>().unwrap());
    match cmd {
        "pingpong" => pingpong(n.unwrap_or(40_000_000)),
        "pingpong-noinline" => pingpong_noinline(n.unwrap_or(40_000_000)),
        "mixed" => mixed(n.unwrap_or(20_000_000)),
        _ => { eprintln!("usage: wire-matching-bench pingpong|pingpong-noinline|mixed [ops]"); std::process::exit(2); }
    }
}
