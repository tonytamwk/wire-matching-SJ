package wirematching;

/** Market event kind; values match the Rust `#[repr(u8)] enum EventKind`. */
public final class EventKind {
    public static final int NONE           = 0;
    public static final int ADD_ORDER      = 1;
    public static final int ORDER_EXECUTED = 2;
    public static final int ORDER_CANCEL   = 3;
    public static final int ORDER_DELETE   = 4;
    public static final int ORDER_REPLACE  = 5;
    public static final int TRADE          = 6;
    public static final int BBO_UPDATE     = 7;
}
