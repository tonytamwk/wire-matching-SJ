package wirematching;

/** The fields of wire-exchange's MarketEvent that the matching engine writes. */
public final class MarketEvent {
    public long timestampNs;
    public long orderId;
    public long newOrderId;
    public int  price;
    public int  shares;
    public long matchNumber;
    public long symbol;      // 8 ASCII bytes, little-endian
    public int  kind;        // EventKind
    public int  side;        // Side
    public int  stockLocate;

    public void clear() {
        timestampNs = 0L;
        orderId = 0L;
        newOrderId = 0L;
        price = 0;
        shares = 0;
        matchNumber = 0L;
        symbol = 0L;
        kind = EventKind.NONE;
        side = Side.BUY;
        stockLocate = 0;
    }
}
