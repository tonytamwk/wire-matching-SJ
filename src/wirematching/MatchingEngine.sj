package wirematching;

/**
 * Single-symbol price-level matching engine, ported from wire-matching/src/lib.rs.
 *
 * Storage is struct-of-slots in flat primitive arrays (no per-order objects):
 *   orders : int[MAX_ORDERS * 4]  -> {price, shares, next, meta}
 *            meta = generation (bits 0..15) | side (bits 16..23) | active (bit 24)
 *            16 bytes per slot, the same size as the Rust OrderSlot.
 *   levels : long[PRICE_SLOTS * 4] per side -> {totalShares, head, orderCount, tail}
 *            32 bytes per level, the same size as the Rust PriceLevel.
 *            A level is active exactly when orderCount != 0 (the Rust `active`
 *            flag always equals that), so it is not stored separately.
 *
 * Prices are non-negative ints; NO_ASK (Integer.MAX_VALUE) stands in for the
 * Rust u32::MAX "no ask" sentinel. SuperJ has no unsigned ints.
 *
 * Constants are spelled as plain or hex literals on purpose: on SuperJ
 * 1.3.11984 a `static final int` initialised with `-1`, `Integer.MAX_VALUE` or
 * `A - 1` becomes a mutable global set in the class initialiser, so every use
 * is a memory load; a literal is emitted as an LLVM constant and folded.
 *
 * The hot methods carry @NoBoundsCheck, as the Rust uses unchecked pointer
 * access: every index is a price masked to PRICE_SLOTS, an order id from the
 * engine's own free list, or (cancelOrder) range-checked first. Measured cost
 * of the checks: about +12% cycles on pingpong and +8% on mixed.
 *
 * The matching semantics are the Rust engine's, unchanged: an incoming order
 * trades against at most the head order of the best opposite level (one fill),
 * and any remainder rests at its own price.
 */
public final class MatchingEngine {
    public static final int MAX_ORDERS  = 65536;
    public static final int PRICE_SLOTS = 65536;
    public static final int NULL_IDX    = 0xFFFFFFFF;
    public static final int NO_ASK      = 0x7FFFFFFF;

    static final int PRICE_MASK = 0xFFFF;

    // order slot field offsets
    static final int O_PRICE  = 0;
    static final int O_SHARES = 1;
    static final int O_NEXT   = 2;
    static final int O_META   = 3;

    static final int GEN_MASK   = 0xFFFF;
    static final int SIDE_SHIFT = 16;
    static final int ACTIVE_BIT = 0x1000000;
    static final int SIDE_BITS  = 0xFF0000;

    // level field offsets
    // total and count are not adjacent on purpose: adjacent, LLVM merged their
    // two 8-byte updates into one 16-byte vector load+store, which could not be
    // forwarded from the separate 8-byte stores of the previous call (a
    // store-forwarding stall measured at 74% of pingpong's time).
    static final int L_TOTAL = 0;
    static final int L_COUNT = 2;
    static final int L_HEAD  = 1;
    static final int L_TAIL  = 3;

    private final int[]  orders;
    private final long[] bids;
    private final long[] asks;
    private int  freeHead;
    private int  bestBid;
    private int  minBid;
    private int  bestAsk;
    private int  maxAsk;
    private long matchNumber;
    private final long symbol;

    public MatchingEngine(long symbol) {
        this.symbol = symbol;
        orders = new int[MAX_ORDERS * 4];
        bids = new long[PRICE_SLOTS * 4];
        asks = new long[PRICE_SLOTS * 4];
        for (int i = 0; i < MAX_ORDERS; i++) {
            orders[i * 4 + O_NEXT] = i + 1 < MAX_ORDERS ? i + 1 : NULL_IDX;
        }
        for (int i = 0; i < PRICE_SLOTS; i++) {
            int b = i * 4;
            bids[b + L_HEAD] = NULL_IDX;
            bids[b + L_TAIL] = NULL_IDX;
            asks[b + L_HEAD] = NULL_IDX;
            asks[b + L_TAIL] = NULL_IDX;
        }
        freeHead = 0;
        bestBid = 0;
        minBid = 0;
        bestAsk = NO_ASK;
        maxAsk = 0;
        matchNumber = 0L;
    }

    /** Packs up to 8 ASCII bytes little-endian, like the Rust `[u8; 8]` symbol. */
    public static long symbolOf(String s) {
        long v = 0L;
        for (int i = 0; i < 8; i++) {
            long b = i < s.length() ? (long) (s.byteAt(i) & 0xFF) : 0x20L;
            v |= b << (8 * i);
        }
        return v;
    }

    /**
     * Matches an incoming limit order. Fills {@code out} (caller-owned, reused
     * across calls, so the hot path allocates nothing) and returns its fillCount.
     *
     * One flat method on purpose: arrays and hot fields are read into locals
     * once and written back once. Split into helpers (or with `matchNumber++`
     * in place) this ran ~2x the cycles: every field store through `out` forced
     * a reload of the engine's fields, putting store-to-load forwarding on the
     * critical path.
     */
    @NoBoundsCheck
    public int matchOrder(int price, int shares, int side, long timestampNs, MatchResult out) {
        int[] ord = orders;
        MarketEvent f = out.fill;
        f.clear();
        out.fillCount = 0;
        out.restingOrderId = NULL_IDX;
        out.restingGeneration = 0;

        boolean buy = side == Side.BUY;
        int remaining = shares;
        int best = buy ? bestAsk : bestBid;
        boolean crosses = buy ? (best <= price && best != NO_ASK) : (best >= price && best != 0);
        if (crosses) {
            long[] lv = buy ? asks : bids;
            int l = (best & PRICE_MASK) * 4;
            long count = lv[l + L_COUNT];
            int headIdx = (int) lv[l + L_HEAD];
            if (count != 0L && headIdx != NULL_IDX) {
                int o = headIdx * 4;
                int orderShares = ord[o + O_SHARES];
                int fillQty = remaining < orderShares ? remaining : orderShares;
                long mn = matchNumber + 1L;
                matchNumber = mn;
                f.timestampNs = timestampNs;
                f.orderId = headIdx;
                f.price = best;
                f.shares = fillQty;
                f.matchNumber = mn;
                f.symbol = symbol;
                f.kind = EventKind.TRADE;
                f.side = buy ? Side.SELL : Side.BUY;
                out.fillCount = 1;

                remaining -= fillQty;
                orderShares -= fillQty;
                ord[o + O_SHARES] = orderShares;
                lv[l + L_TOTAL] -= fillQty;
                if (orderShares == 0) {
                    int next = ord[o + O_NEXT];
                    lv[l + L_HEAD] = next;
                    if (next == NULL_IDX) lv[l + L_TAIL] = NULL_IDX;
                    lv[l + L_COUNT] = count - 1L;
                    int meta = ord[o + O_META];
                    ord[o + O_META] = ((meta + 1) & GEN_MASK) | (meta & SIDE_BITS);
                    ord[o + O_NEXT] = freeHead;
                    freeHead = headIdx;
                    if (count == 1L) {
                        if (buy) advanceBestAsk(); else advanceBestBid();
                    }
                }
            }
        }
        if (remaining <= 0) return out.fillCount;

        int oid = freeHead;
        if (oid == NULL_IDX) return out.fillCount;
        int o = oid * 4;
        freeHead = ord[o + O_NEXT];
        int gen = ord[o + O_META] & GEN_MASK;
        ord[o + O_PRICE] = price;
        ord[o + O_SHARES] = remaining;
        ord[o + O_NEXT] = NULL_IDX;
        ord[o + O_META] = gen | (side << SIDE_SHIFT) | ACTIVE_BIT;

        long[] lv = buy ? bids : asks;
        int l = (price & PRICE_MASK) * 4;
        int tail = (int) lv[l + L_TAIL];
        if (tail != NULL_IDX) {
            ord[tail * 4 + O_NEXT] = oid;
        } else {
            lv[l + L_HEAD] = oid;
        }
        lv[l + L_TAIL] = oid;
        lv[l + L_COUNT] += 1L;
        lv[l + L_TOTAL] += remaining;
        if (buy) {
            if (price > bestBid) bestBid = price;
            if (price < minBid || minBid == 0) minBid = price;
        } else {
            if (price < bestAsk) bestAsk = price;
            if (price > maxAsk) maxAsk = price;
        }
        out.restingOrderId = oid;
        out.restingGeneration = gen;
        return out.fillCount;
    }

    /** Marks a slot inactive, bumps its generation and pushes it on the free list. */
    @NoBoundsCheck
    private void retire(int oid) {
        int o = oid * 4;
        int meta = orders[o + O_META];
        int gen = (meta + 1) & GEN_MASK;
        orders[o + O_META] = gen | (meta & SIDE_BITS);
        orders[o + O_NEXT] = freeHead;
        freeHead = oid;
    }

    @NoBoundsCheck
    public boolean cancelOrder(int orderId, int generation) {
        if (orderId < 0 || orderId >= MAX_ORDERS) return false;
        int o = orderId * 4;
        int meta = orders[o + O_META];
        if ((meta & ACTIVE_BIT) == 0 || (meta & GEN_MASK) != generation) return false;

        int price = orders[o + O_PRICE];
        int shares = orders[o + O_SHARES];
        int side = (meta >>> SIDE_SHIFT) & 0xFF;
        int l = (price & PRICE_MASK) * 4;
        long[] levels = side == Side.BUY ? bids : asks;

        removeFromLevel(levels, l, orderId);
        long total = levels[l + L_TOTAL] - shares;
        levels[l + L_TOTAL] = total < 0L ? 0L : total;
        if (levels[l + L_COUNT] == 0L) {
            if (side == Side.BUY) {
                if (price == bestBid) advanceBestBid();
            } else {
                if (price == bestAsk) advanceBestAsk();
            }
        }
        retire(orderId);
        return true;
    }

    @NoBoundsCheck
    private void removeFromLevel(long[] levels, int l, int target) {
        int head = (int) levels[l + L_HEAD];
        if (head == target) {
            int next = orders[target * 4 + O_NEXT];
            levels[l + L_HEAD] = next;
            if (next == NULL_IDX) levels[l + L_TAIL] = NULL_IDX;
            levels[l + L_COUNT] -= 1L;
            return;
        }
        int prev = head;
        while (prev != NULL_IDX) {
            int next = orders[prev * 4 + O_NEXT];
            if (next == target) {
                orders[prev * 4 + O_NEXT] = orders[target * 4 + O_NEXT];
                if (levels[l + L_TAIL] == target) levels[l + L_TAIL] = prev;
                levels[l + L_COUNT] -= 1L;
                return;
            }
            prev = next;
        }
    }

    @NoBoundsCheck
    private void advanceBestAsk() {
        if (bestAsk >= maxAsk || maxAsk == 0) {
            bestAsk = NO_ASK;
            maxAsk = 0;
            return;
        }
        for (int p = bestAsk + 1; p <= maxAsk; p++) {
            if (asks[(p & PRICE_MASK) * 4 + L_COUNT] != 0L) {
                bestAsk = p;
                return;
            }
        }
        bestAsk = NO_ASK;
        maxAsk = 0;
    }

    @NoBoundsCheck
    private void advanceBestBid() {
        if (bestBid <= minBid || bestBid == 0) {
            bestBid = 0;
            minBid = 0;
            return;
        }
        for (int p = bestBid - 1; p >= minBid; p--) {
            if (bids[(p & PRICE_MASK) * 4 + L_COUNT] != 0L) {
                bestBid = p;
                return;
            }
            if (p == 0) break;
        }
        bestBid = 0;
        minBid = 0;
    }

    /** Writes the current best bid/offer into {@code out}. */
    public void bbo(Bbo out) {
        boolean haveAsk = bestAsk != NO_ASK;
        out.bidPrice = bestBid;
        out.bidShares = bestBid > 0 ? bids[(bestBid & PRICE_MASK) * 4 + L_TOTAL] : 0L;
        out.askPrice = haveAsk ? bestAsk : 0;
        out.askShares = haveAsk ? asks[(bestAsk & PRICE_MASK) * 4 + L_TOTAL] : 0L;
        out.spread = (bestAsk > bestBid && bestBid > 0 && haveAsk) ? bestAsk - bestBid : 0;
    }

    public boolean orderActive(int orderId) {
        if (orderId < 0 || orderId >= MAX_ORDERS) return false;
        return (orders[orderId * 4 + O_META] & ACTIVE_BIT) != 0;
    }

    public int orderGeneration(int orderId) {
        if (orderId < 0 || orderId >= MAX_ORDERS) return 0;
        return orders[orderId * 4 + O_META] & GEN_MASK;
    }

    public int orderShares(int orderId) {
        if (orderId < 0 || orderId >= MAX_ORDERS) return 0;
        return orders[orderId * 4 + O_SHARES];
    }
}
