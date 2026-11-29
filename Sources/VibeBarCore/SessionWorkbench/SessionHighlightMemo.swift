import Foundation

/// A small memo of highlighted message bodies for the raw transcript.
///
/// Keyed by where the body sits — session, message seq, search term, fold
/// state — and validated by what it says: each entry keeps the exact text
/// it was built from, and a lookup whose text differs is a miss. A seq is
/// a position, not an identity: re-reading a session that grew, or merging
/// its Auto Reviews differently (`SessionTranscriptMerge`), can put another
/// message at the same seq, and serving the old highlight there would show
/// text the message does not contain.
///
/// The check costs almost nothing on a hit: the body handed in is normally
/// the same `String` storage the entry holds, which Swift compares by
/// identity before content, and texts of different lengths differ at the
/// first step. Nothing is hashed, and only bodies that are being
/// highlighted are ever looked up. `removeAll()` drops everything when the
/// transcript on screen is replaced.
public final class SessionHighlightMemo<Value> {
    public struct Key: Hashable, Sendable {
        public let subjectID: String
        public let seq: Int
        public let query: String
        public let isExpanded: Bool

        public init(subjectID: String, seq: Int, query: String, isExpanded: Bool) {
            self.subjectID = subjectID
            self.seq = seq
            self.query = query
            self.isExpanded = isExpanded
        }
    }

    private struct Entry {
        let text: String
        let value: Value
    }

    public let capacity: Int
    private var entries: [Key: Entry] = [:]
    private var order: [Key] = []

    public init(capacity: Int = 64) {
        self.capacity = max(1, capacity)
    }

    public var count: Int { entries.count }

    /// The value built for exactly `text` under `key`, building it with
    /// `build` on a miss or when the text at that key changed.
    public func value(for key: Key, text: String, build: (String) -> Value) -> Value {
        if let entry = entries[key], entry.text == text { return entry.value }
        let value = build(text)
        if entries.updateValue(Entry(text: text, value: value), forKey: key) == nil {
            order.append(key)
            if order.count > capacity {
                entries[order.removeFirst()] = nil
            }
        }
        return value
    }

    public func removeAll() {
        entries.removeAll(keepingCapacity: true)
        order.removeAll(keepingCapacity: true)
    }
}
