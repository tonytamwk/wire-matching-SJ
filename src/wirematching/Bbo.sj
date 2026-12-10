package wirematching;

/** Best bid/offer snapshot (wire-exchange lob::Bbo). */
public final class Bbo {
    public int  bidPrice;
    public long bidShares;
    public int  askPrice;
    public long askShares;
    public int  spread;
}
