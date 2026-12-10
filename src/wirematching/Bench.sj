package wirematching;

/**
 * Benchmarks, mirrored line for line by bench/rust/src/main.rs so the two
 * print the same checksums.
 *
 *   pingpong : wire-echo v9_benchmark's matching workload. Sell then buy at
 *              one price, 100 shares each, so every buy fully fills the
 *              resting sell. Best case: one level, one order, no scans.
 *   mixed    : random limit orders over a 64-tick band around 18000, a FIFO
 *              of the 4096 most recent resting orders (the oldest is cancelled
 *              when it overflows) plus a 1-in-4 random cancel. Exercises
 *              partial fills, deep queues, mid-queue cancel walks and best-price
 *              rescans.
 */
public final class Bench {
    static final int RING = 4096;

    static long rng;

    static long next() {
        long x = rng;
        x ^= x >>> 12;
        x ^= x << 25;
        x ^= x >>> 27;
        rng = x;
        return x * 0x2545F4914F6CDD1DL;
    }

    static long mix(long h, long v) {
        return h * 31L + v;
    }

    public static void pingpong(long ops) {
        MatchingEngine engine = new MatchingEngine(MatchingEngine.symbolOf("AAPL"));
        MatchResult r = new MatchResult();
        for (int i = 0; i < 100000; i++) {
            int s = (i & 1) == 0 ? Side.SELL : Side.BUY;
            engine.matchOrder(18000, 100, s, 1000L + i, r);
        }

        long fills = 0L;
        long filledShares = 0L;
        long t0 = System.nanoTime();
        for (long i = 0L; i < ops / 2L; i++) {
            long ts = 1000L + i * 2L;
            engine.matchOrder(18000, 100, Side.SELL, ts, r);
            filledShares += r.fill.shares;
            fills += engine.matchOrder(18000, 100, Side.BUY, ts + 1L, r);
            filledShares += r.fill.shares;
        }
        long ns = System.nanoTime() - t0;
        long check = mix(fills, filledShares);
        report("pingpong", ops, ns, check);
        if (fills != ops / 2L) {
            System.out.println("FAIL: expected " + (ops / 2L) + " fills, got " + fills);
            System.exit(1);
        }
    }

    public static void mixed(long ops) {
        MatchingEngine engine = new MatchingEngine(MatchingEngine.symbolOf("AAPL"));
        MatchResult r = new MatchResult();
        Bbo bbo = new Bbo();
        int[] ringId = new int[RING];
        int[] ringGen = new int[RING];
        for (int i = 0; i < RING; i++) ringId[i] = MatchingEngine.NULL_IDX;
        long head = 0L;     // next ring write position
        rng = 0x9E3779B97F4A7C15L;

        long h = 0L;
        long t0 = System.nanoTime();
        for (long i = 0L; i < ops; i++) {
            long x = next();
            if ((x & 3L) == 0L) {
                int k = (int) ((x >>> 8) & (RING - 1));
                boolean ok = engine.cancelOrder(ringId[k], ringGen[k]);
                h = mix(h, ok ? 1L : 0L);
                continue;
            }
            int side = ((x >>> 2) & 1L) == 0L ? Side.BUY : Side.SELL;
            int off = (int) ((x >>> 16) & 63L) - 32;
            int price = side == Side.BUY ? 18000 + off : 18000 - off;
            int shares = 1 + (int) ((x >>> 32) & 511L);
            engine.matchOrder(price, shares, side, i, r);
            h = mix(h, r.fillCount);
            h = mix(h, r.fill.price);
            h = mix(h, r.fill.shares);
            h = mix(h, r.fill.orderId);
            h = mix(h, r.fill.matchNumber);
            h = mix(h, r.restingOrderId & 0xFFFFFFFFL);
            h = mix(h, r.restingGeneration);
            if (r.restingOrderId != MatchingEngine.NULL_IDX) {
                int k = (int) (head & (RING - 1));
                if (ringId[k] != MatchingEngine.NULL_IDX) {
                    boolean ok = engine.cancelOrder(ringId[k], ringGen[k]);
                    h = mix(h, ok ? 1L : 0L);
                }
                ringId[k] = r.restingOrderId;
                ringGen[k] = r.restingGeneration;
                head++;
            }
        }
        long ns = System.nanoTime() - t0;
        engine.bbo(bbo);
        h = mix(h, bbo.bidPrice);
        h = mix(h, bbo.bidShares);
        h = mix(h, bbo.askPrice);
        h = mix(h, bbo.askShares);
        report("mixed", ops, ns, h);
    }

    static void report(String name, long ops, long ns, long check) {
        double nsPerOp = (double) ns / (double) ops;
        double mops = (double) ops * 1000.0 / (double) ns;
        System.out.println(String.format("%-9s ops=%d ns/op=%.3f Mops/s=%.1f check=%016x",
                name, ops, nsPerOp, mops, check));
    }
}
