/// A file can hold readings from several versions of the app. A row this
/// build cannot decode must not make all its neighbors unreadable.
struct LossyHistoryEntry<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) throws {
        value = try? Value(from: decoder)
    }
}
