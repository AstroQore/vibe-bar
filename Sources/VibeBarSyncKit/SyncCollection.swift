/// Wire names and payload bounds that the record layer and the collection
/// codecs must agree on.
public enum SyncCollection {
    public static let quotaForecast = "quota-forecast"
    public static let library = "library"
    public static let quotaPayloadLimit = 400 * 1024
    public static let sessionBlockLimit = 512 * 1024
    public static let transcriptPayloadLimit = 640 * 1024
}
