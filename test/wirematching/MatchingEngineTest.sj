// UNIT
package wirematching;

import sj.test.Asserts;

/** The tests in wire-matching/src/lib.rs, plus cases for cancel walks and best-price rescans. */
class MatchingEngineTest {
    @Test
    static void matchBuyAgainstRestingAsk() {
        MatchingEngine e = new MatchingEngine(MatchingEngine.symbolOf("AAPL"));
        MatchResult r1 = new MatchResult();
        MatchResult r2 = new MatchResult();
        e.matchOrder(18010, 200, Side.SELL, 1000L, r1);
        Asserts.assertEquals("r1 fills", 0, r1.fillCount);
        Asserts.assertNotEquals("r1 rests", MatchingEngine.NULL_IDX, r1.restingOrderId);
        e.matchOrder(18010, 100, Side.BUY, 2000L, r2);
        Asserts.assertEquals("r2 fills", 1, r2.fillCount);
        Asserts.assertEquals("price", 18010, r2.fill.price);
        Asserts.assertEquals("shares", 100, r2.fill.shares);
        Asserts.assertEquals("kind", EventKind.TRADE, r2.fill.kind);
        Asserts.assertEquals("r2 does not rest", MatchingEngine.NULL_IDX, r2.restingOrderId);
        Asserts.assertEquals("left", 100, e.orderShares(r1.restingOrderId));
    }

    @Test
    static void matchSellAgainstRestingBid() {
        MatchingEngine e = new MatchingEngine(MatchingEngine.symbolOf("MSFT"));
        MatchResult r1 = new MatchResult();
        MatchResult r2 = new MatchResult();
        e.matchOrder(18000, 300, Side.BUY, 1000L, r1);
        Asserts.assertEquals("r1 fills", 0, r1.fillCount);
        Asserts.assertNotEquals("r1 rests", MatchingEngine.NULL_IDX, r1.restingOrderId);
        e.matchOrder(18000, 150, Side.SELL, 2000L, r2);
        Asserts.assertEquals("r2 fills", 1, r2.fillCount);
        Asserts.assertEquals("price", 18000, r2.fill.price);
        Asserts.assertEquals("shares", 150, r2.fill.shares);
        Asserts.assertEquals("left", 150, e.orderShares(r1.restingOrderId));
    }

    @Test
    static void cancelWithAbaGeneration() {
        MatchingEngine e = new MatchingEngine(MatchingEngine.symbolOf("TSLA"));
        MatchResult r = new MatchResult();
        e.matchOrder(18000, 100, Side.BUY, 1000L, r);
        int oid = r.restingOrderId;
        int gen = r.restingGeneration;
        Asserts.assertTrue("cancel", e.cancelOrder(oid, gen));
        Asserts.assertFalse("inactive", e.orderActive(oid));
        Asserts.assertFalse("second cancel", e.cancelOrder(oid, gen));
    }

    @Test
    static void bboTracking() {
        MatchingEngine e = new MatchingEngine(MatchingEngine.symbolOf("AAPL"));
        MatchResult r = new MatchResult();
        Bbo b = new Bbo();
        e.matchOrder(18000, 100, Side.BUY, 1000L, r);
        e.matchOrder(18010, 200, Side.SELL, 2000L, r);
        e.bbo(b);
        Asserts.assertEquals("bid", 18000, b.bidPrice);
        Asserts.assertEquals("ask", 18010, b.askPrice);
        Asserts.assertEquals("spread", 10, b.spread);
        Asserts.assertEquals("bid qty", 100L, b.bidShares);
        Asserts.assertEquals("ask qty", 200L, b.askShares);
    }

    @Test
    static void cancelMidQueueKeepsFifo() {
        MatchingEngine e = new MatchingEngine(MatchingEngine.symbolOf("AAPL"));
        MatchResult a = new MatchResult();
        MatchResult b = new MatchResult();
        MatchResult c = new MatchResult();
        MatchResult t = new MatchResult();
        e.matchOrder(18000, 10, Side.SELL, 1L, a);
        e.matchOrder(18000, 20, Side.SELL, 2L, b);
        e.matchOrder(18000, 30, Side.SELL, 3L, c);
        Asserts.assertTrue("cancel middle", e.cancelOrder(b.restingOrderId, b.restingGeneration));
        Asserts.assertTrue("cancel tail", e.cancelOrder(c.restingOrderId, c.restingGeneration));
        e.matchOrder(18000, 10, Side.BUY, 4L, t);
        Asserts.assertEquals("fills head", (long) a.restingOrderId, t.fill.orderId);
        Bbo q = new Bbo();
        e.bbo(q);
        Asserts.assertEquals("level emptied", 0, q.askPrice);
        MatchResult d = new MatchResult();
        e.matchOrder(18000, 5, Side.SELL, 5L, d);
        e.matchOrder(18000, 5, Side.BUY, 6L, t);
        Asserts.assertEquals("tail reset after cancel", (long) d.restingOrderId, t.fill.orderId);
    }

    @Test
    static void bestAskAdvancesToNextLevel() {
        MatchingEngine e = new MatchingEngine(MatchingEngine.symbolOf("AAPL"));
        MatchResult r = new MatchResult();
        Bbo q = new Bbo();
        e.matchOrder(18010, 100, Side.SELL, 1L, r);
        e.matchOrder(18015, 100, Side.SELL, 2L, r);
        e.matchOrder(18020, 100, Side.BUY, 3L, r);
        Asserts.assertEquals("one fill", 1, r.fillCount);
        Asserts.assertEquals("at best", 18010, r.fill.price);
        e.bbo(q);
        Asserts.assertEquals("next ask", 18015, q.askPrice);
    }

    @Test
    static void generationWrapsAt16Bits() {
        MatchingEngine e = new MatchingEngine(MatchingEngine.symbolOf("AAPL"));
        MatchResult r = new MatchResult();
        for (int i = 0; i < 65536; i++) {
            e.matchOrder(18000, 1, Side.BUY, i, r);
            e.cancelOrder(r.restingOrderId, r.restingGeneration);
        }
        Asserts.assertEquals("slot 0 wrapped", 0, e.orderGeneration(0));
    }
}
