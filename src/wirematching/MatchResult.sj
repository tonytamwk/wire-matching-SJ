package wirematching;

/** Result of MatchingEngine.matchOrder. Caller-owned and reused across calls. */
public final class MatchResult {
    public final MarketEvent fill = new MarketEvent();
    public int fillCount;
    public int restingOrderId = MatchingEngine.NULL_IDX;
    public int restingGeneration;

    public void clear() {
        fill.clear();
        fillCount = 0;
        restingOrderId = MatchingEngine.NULL_IDX;
        restingGeneration = 0;
    }
}
