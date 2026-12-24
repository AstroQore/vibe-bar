/// Wire names and payload bounds that the record layer and the collection
/// codecs must agree on.
public enum SyncCollection {
    public static let device = "device"
    public static let usage = "usage"
    public static let usageSummary = "usage-summary"
    public static let quota = "quota"
    public static let session = "session"
    public static let transcript = "transcript"
    public static let request = "request"
    public static let quotaForecast = "quota-forecast"
    public static let library = "library"
    public static let quotaPayloadLimit = 400 * 1024
    public static let sessionBlockLimit = 512 * 1024
    public static let transcriptPayloadLimit = 640 * 1024
    /// The largest `usage_cost_day` or `usage_token_day` payload a viewer
    /// reads. A cost day carries at most 20 model rows of at most 256-byte
    /// names, a few KiB at worst; the bound is what lets a viewer skip the
    /// collection's request detail (`usage_hour`, up to 600 KiB each)
    /// without opening it.
    public static let usageDayPayloadLimit = 32 * 1024
    /// Request records (transcript requests and answers) are a few hundred
    /// bytes; a reader looking one up by nonce opens nothing larger.
    public static let requestPayloadLimit = 16 * 1024
}
