import Foundation
import SQLite3

/// What a request lets through, stated so the index can apply it in SQL
/// (`MemoryIndexDatabase.candidateNotes`).
struct MemoryCandidateFilter: Sendable, Equatable {
    var classes: Set<MemoryFolderClass>
    var statuses: Set<MemoryNoteStatus>
    var kind: String? = nil
    var onlyDomain: String? = nil
    var excludedDomains: Set<String> = []
    /// Leave out every segregated domain but `allowedDomain`.
    var restrictDomains = false
    var allowedDomain: String? = nil
    var frontMatterScope: String? = nil
    var projectSlug: String? = nil

    /// Narrower than folder class, status and domains: a term's corpus-wide
    /// note set must then be read again with the filter in SQL. Domains alone
    /// are a path prefix, applied to that set directly (`admitsDomain`).
    var narrowsBeyondDomains: Bool {
        kind != nil || frontMatterScope != nil || projectSlug != nil
    }

    /// Whether a note at `path` passes the domain filters; `restricted` is
    /// the vault's segregated top-level folders.
    func admitsDomain(path: String, restricted: [String]) -> Bool {
        let top = path.split(separator: "/").first.map(String.init) ?? ""
        let domain = restricted.contains(top) ? top : nil
        if let onlyDomain, domain != onlyDomain { return false }
        if let domain, excludedDomains.contains(domain) { return false }
        if restrictDomains, let domain, domain != allowedDomain { return false }
        return true
    }
}

/// What the index keeps per note: everything retrieval, ranking and review
/// need without re-reading the file. The body lives in `chunks`.
public struct MemoryNoteRecord: Codable, Hashable, Sendable {
    public var path: String
    public var basename: String
    public var folderClass: MemoryFolderClass
    public var id: String?
    public var kind: String?
    public var title: String
    public var status: String
    public var scope: String
    public var entities: [String]
    public var pinned: Bool
    public var verified: String?
    public var volatility: String?
    public var source: String?
    public var origin: String?
    public var author: String?
    public var created: String?
    public var updated: String?
    public var tags: [String]
    /// Obsidian `aliases` (§ 4). Records stored before this key existed
    /// are rebuilt, not decoded: schema 2 replaced them.
    public var aliases: [String]
    public var supersedes: [String]
    public var supersededBy: [String]
    public var contradicts: [String]
    public var issues: [MemoryNoteIssue]
    public var characterCount: Int
    public var isHub: Bool
    public var openTasks: [String]
    public var mtimeNs: Int64
    public var fileSize: Int64

    /// The segregated domain (first folder) of a note in one, else `nil`.
    public var domain: String? {
        folderClass == .segregated ? path.split(separator: "/").first.map(String.init) : nil
    }
    public var statusValue: MemoryNoteStatus { MemoryNoteStatus(rawValue: status) ?? .active }
    public var kindValue: MemoryNoteKind? { kind.flatMap(MemoryNoteKind.init(rawValue:)) }
    public var scopeValue: MemoryScope { MemoryScope(raw: scope) }
    /// The note's handle in tool calls: its id, or its basename when the user
    /// wrote it without one.
    public var handle: String { id ?? basename }
    /// Hubs this note names in `entities`, as link keys.
    public var entityKeys: [String] {
        entities.compactMap { MemoryMarkdown.frontMatterLink($0)?.key ?? MemoryMarkdown.linkKey($0) }
    }

    init(note: MemoryParsedNote, mtimeNs: Int64, fileSize: Int64) {
        path = note.relativePath
        basename = note.basename
        folderClass = note.folderClass
        id = note.id
        kind = note.kindRaw
        title = note.title
        status = note.status.rawValue
        scope = note.scopeRaw ?? "global"
        entities = note.entities
        pinned = note.pinned
        verified = note.verified
        volatility = note.volatilityRaw
        source = note.sourceRaw
        origin = note.origin
        author = note.author
        created = note.created
        updated = note.updated
        tags = note.tags
        aliases = note.aliases
        supersedes = note.supersedes
        supersededBy = note.supersededBy
        contradicts = note.contradicts
        issues = note.issues
        characterCount = note.characterCount
        isHub = note.isHub
        openTasks = note.isHub ? MemoryMarkdown.openTasks(in: note.body) : []
        self.mtimeNs = mtimeNs
        self.fileSize = fileSize
    }
}

/// One lexical hit.
public struct MemoryChunkHit: Hashable, Sendable {
    public let path: String
    public let ordinal: Int
    public let heading: String
    public let text: String
    /// Lower is better (SQLite `bm25`), or a synthetic rank for fallbacks.
    public let rank: Double
}

/// `index.sqlite3`: notes, chunks, an FTS5 trigram table over chunk text and
/// each note's names, a word/bigram FTS5 table (CJK bigrams and Latin words,
/// for two-character terms and word-start matches), and the link graph (§ 5). Owned by one `MemoryIndex` actor; not
/// thread-safe on its own beyond SQLite's FULLMUTEX.
final class MemoryIndexDatabase {
    /// 2: `chunk_bigram`, and the title column also holds aliases, entity
    /// names and a hub's slug. 3: `chunk_bigram` holds every Latin word (the
    /// word-start match), and `links` every `entities` value, bare slugs
    /// included. 4: one-character Latin words too, so compound terms such
    /// as `v2.0` match. 5: the word index keeps diacritics (#507). 6: every
    /// column also holds its joined CJK spans
    /// (`MemoryQueryAnalyzer.cjkJoinedSpans`), so `家里群` finds `「家里」群`.
    /// 7: an independent name-trigram column in the word index.
    /// A different version is rebuilt from the vault.
    static let schemaVersion: Int32 = 7
    private let db: TimelineSQLite
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()
    /// Moves on every change to `notes` through this handle, so a reader's
    /// cache (the Workbench's browse catalog) knows when it is stale. In
    /// memory only; nothing about it is stored.
    private(set) var revision: UInt64 = 0

    init?(url: URL) {
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        guard var opened = TimelineSQLite(url: url) else { return nil }
        if opened.userVersion != Self.schemaVersion {
            // Derived data: a different schema is rebuilt, never migrated.
            opened.close()
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: url.path + suffix)
            }
            // A file that could not be removed still holds the old tables.
            // Stamping the new version on it would stop every later rebuild
            // and leave statements that name the new columns failing, so the
            // index is reported unavailable and the next launch tries again.
            guard !FileManager.default.fileExists(atPath: url.path) else { return nil }
            guard let fresh = TimelineSQLite(url: url) else { return nil }
            opened = fresh
        }
        db = opened
        db.exec("PRAGMA journal_mode = WAL")
        db.exec("PRAGMA synchronous = NORMAL")
        guard db.exec("""
            CREATE TABLE IF NOT EXISTS notes (
                path TEXT PRIMARY KEY,
                id TEXT,
                basename_key TEXT NOT NULL,
                folder_class TEXT NOT NULL,
                status TEXT NOT NULL,
                kind TEXT,
                is_hub INTEGER NOT NULL,
                pinned INTEGER NOT NULL,
                mtime_ns INTEGER NOT NULL,
                file_size INTEGER NOT NULL,
                record TEXT NOT NULL
            );
            CREATE INDEX IF NOT EXISTS notes_id ON notes(id);
            CREATE INDEX IF NOT EXISTS notes_basename ON notes(basename_key);
            CREATE INDEX IF NOT EXISTS notes_scope ON notes(json_extract(record, '$.scope'));
            CREATE TABLE IF NOT EXISTS chunks (
                rowid INTEGER PRIMARY KEY,
                path TEXT NOT NULL,
                ordinal INTEGER NOT NULL,
                heading TEXT NOT NULL,
                text TEXT NOT NULL
            );
            CREATE INDEX IF NOT EXISTS chunks_path ON chunks(path);
            CREATE VIRTUAL TABLE IF NOT EXISTS chunk_fts USING fts5(
                title, heading, text, tokenize = 'trigram'
            );
            CREATE VIRTUAL TABLE IF NOT EXISTS chunk_bigram USING fts5(
                title, heading, text, name_trigrams, tokenize = 'unicode61 remove_diacritics 0'
            );
            CREATE TABLE IF NOT EXISTS links (
                src_path TEXT NOT NULL,
                target_key TEXT NOT NULL
            );
            CREATE INDEX IF NOT EXISTS links_src ON links(src_path);
            CREATE INDEX IF NOT EXISTS links_target ON links(target_key);
            CREATE TABLE IF NOT EXISTS embeddings (
                chunk_rowid INTEGER PRIMARY KEY,
                model TEXT NOT NULL,
                vector BLOB NOT NULL
            );
            """) else {
            db.close()
            return nil
        }
        db.userVersion = Self.schemaVersion
    }

    deinit { db.close() }

    // MARK: Transactions

    func begin() { db.exec("BEGIN IMMEDIATE") }
    func commit() { db.exec("COMMIT") }

    // MARK: Writes

    func fileStates() -> [String: (mtimeNs: Int64, size: Int64, folderClass: MemoryFolderClass?)] {
        guard let statement = db.prepare("SELECT path, mtime_ns, file_size, folder_class FROM notes") else { return [:] }
        defer { sqlite3_finalize(statement) }
        var result: [String: (Int64, Int64, MemoryFolderClass?)] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let path = db.columnText(statement, 0) else { continue }
            let folderClass = db.columnText(statement, 3).flatMap(MemoryFolderClass.init(rawValue:))
            result[path] = (sqlite3_column_int64(statement, 1), sqlite3_column_int64(statement, 2), folderClass)
        }
        return result
    }

    /// Re-classifies an unchanged note after `memory.json`'s `restricted` or
    /// `cold` lists moved: the class is derived from the path and the config,
    /// not the file, so the stored record is patched without re-reading it.
    /// The domain follows, being derived from the class and the path.
    func updateFolderClass(path: String, to folderClass: MemoryFolderClass) {
        guard var record = record(path: path) else { return }
        revision &+= 1
        record.folderClass = folderClass
        guard let recordJSON = try? encoder.encode(record),
              let statement = db.prepare("UPDATE notes SET folder_class = ?, record = ? WHERE path = ?")
        else { return }
        db.bindText(statement, 1, folderClass.rawValue)
        db.bindText(statement, 2, String(decoding: recordJSON, as: UTF8.self))
        db.bindText(statement, 3, path)
        sqlite3_step(statement)
        sqlite3_finalize(statement)
    }

    func upsert(_ note: MemoryParsedNote, mtimeNs: Int64, fileSize: Int64) {
        delete(path: note.relativePath)
        let record = MemoryNoteRecord(note: note, mtimeNs: mtimeNs, fileSize: fileSize)
        guard let recordJSON = try? encoder.encode(record),
              let insert = db.prepare("""
                INSERT INTO notes (path, id, basename_key, folder_class, status, kind, is_hub, pinned,
                    mtime_ns, file_size, record) VALUES (?,?,?,?,?,?,?,?,?,?,?)
                """)
        else { return }
        db.bindText(insert, 1, record.path)
        if let id = record.id { db.bindText(insert, 2, id) } else { sqlite3_bind_null(insert, 2) }
        db.bindText(insert, 3, record.basename.lowercased())
        db.bindText(insert, 4, record.folderClass.rawValue)
        db.bindText(insert, 5, record.status)
        if let kind = record.kind { db.bindText(insert, 6, kind) } else { sqlite3_bind_null(insert, 6) }
        sqlite3_bind_int(insert, 7, record.isHub ? 1 : 0)
        sqlite3_bind_int(insert, 8, record.pinned ? 1 : 0)
        sqlite3_bind_int64(insert, 9, mtimeNs)
        sqlite3_bind_int64(insert, 10, fileSize)
        db.bindText(insert, 11, String(decoding: recordJSON, as: UTF8.self))
        sqlite3_step(insert)
        sqlite3_finalize(insert)

        var chunks = MemoryMarkdown.chunks(body: note.body)
        if chunks.isEmpty { chunks = [MemoryChunk(ordinal: 0, heading: "", text: note.title)] }
        if let chunkInsert = db.prepare("INSERT INTO chunks (path, ordinal, heading, text) VALUES (?,?,?,?)"),
           let ftsInsert = db.prepare("INSERT INTO chunk_fts (rowid, title, heading, text) VALUES (?,?,?,?)"),
           let bigramInsert = db.prepare("INSERT INTO chunk_bigram (rowid, title, heading, text, name_trigrams) VALUES (?,?,?,?,?)") {
            // Each column carries its joined CJK spans after the text; a
            // name's spans are cut per name, so a title and a tag never join.
            let nameSpans = MemoryQueryAnalyzer.cjkJoinedSpans(Self.searchNameList(of: note).joined(separator: "\n"))
            let searchTitle = Self.searchNames(of: note) + (nameSpans.isEmpty ? "" : "\n" + nameSpans)
            let bigramTitle = MemoryQueryAnalyzer.bigramDocument(searchTitle)
            let phraseNames = [note.title] + note.aliases + (note.isHub ? [note.basename] : [])
            let nameTrigrams = Set(phraseNames.flatMap {
                MemoryQueryAnalyzer.nameTrigramTokens(MemoryQueryAnalyzer.compactName($0))
            }).sorted().joined(separator: " ")
            for (offset, chunk) in chunks.enumerated() {
                let indexedHeading = MemoryQueryAnalyzer.withCJKJoinedSpans(chunk.heading)
                let indexedText = MemoryQueryAnalyzer.withCJKJoinedSpans(chunk.text)
                sqlite3_reset(chunkInsert)
                db.bindText(chunkInsert, 1, note.relativePath)
                sqlite3_bind_int(chunkInsert, 2, Int32(chunk.ordinal))
                db.bindText(chunkInsert, 3, chunk.heading)
                db.bindText(chunkInsert, 4, chunk.text)
                guard sqlite3_step(chunkInsert) == SQLITE_DONE else { continue }
                let rowid = sqlite3_last_insert_rowid(db.handle)
                sqlite3_reset(ftsInsert)
                sqlite3_bind_int64(ftsInsert, 1, rowid)
                db.bindText(ftsInsert, 2, searchTitle)
                db.bindText(ftsInsert, 3, indexedHeading)
                db.bindText(ftsInsert, 4, indexedText)
                sqlite3_step(ftsInsert)
                sqlite3_reset(bigramInsert)
                sqlite3_bind_int64(bigramInsert, 1, rowid)
                db.bindText(bigramInsert, 2, bigramTitle)
                db.bindText(bigramInsert, 3, MemoryQueryAnalyzer.bigramDocument(indexedHeading))
                db.bindText(bigramInsert, 4, MemoryQueryAnalyzer.bigramDocument(indexedText))
                db.bindText(bigramInsert, 5, offset == 0 ? nameTrigrams : "")
                sqlite3_step(bigramInsert)
            }
            sqlite3_finalize(chunkInsert)
            sqlite3_finalize(ftsInsert)
            sqlite3_finalize(bigramInsert)
        }

        if let linkInsert = db.prepare("INSERT INTO links (src_path, target_key) VALUES (?,?)") {
            // Every `entities` value links its hub, written `"[[slug]]"` or as
            // a bare slug, as `MemoryNoteRecord.entityKeys` reads them.
            let entityKeys = note.entities.compactMap { MemoryMarkdown.frontMatterLink($0)?.key ?? MemoryMarkdown.linkKey($0) }
            for key in Set(note.links.map(\.key) + entityKeys) where !key.isEmpty {
                sqlite3_reset(linkInsert)
                db.bindText(linkInsert, 1, note.relativePath)
                db.bindText(linkInsert, 2, key)
                sqlite3_step(linkInsert)
            }
            sqlite3_finalize(linkInsert)
        }
    }

    func delete(path: String) {
        revision &+= 1
        if let statement = db.prepare("SELECT rowid FROM chunks WHERE path = ?") {
            db.bindText(statement, 1, path)
            var rowids: [Int64] = []
            while sqlite3_step(statement) == SQLITE_ROW { rowids.append(sqlite3_column_int64(statement, 0)) }
            sqlite3_finalize(statement)
            if !rowids.isEmpty {
                let list = rowids.map(String.init).joined(separator: ",")
                db.exec("DELETE FROM chunk_fts WHERE rowid IN (\(list))")
                db.exec("DELETE FROM chunk_bigram WHERE rowid IN (\(list))")
                db.exec("DELETE FROM embeddings WHERE chunk_rowid IN (\(list))")
            }
        }
        for sql in ["DELETE FROM chunks WHERE path = ?", "DELETE FROM links WHERE src_path = ?", "DELETE FROM notes WHERE path = ?"] {
            if let statement = db.prepare(sql) {
                db.bindText(statement, 1, path)
                sqlite3_step(statement)
                sqlite3_finalize(statement)
            }
        }
    }

    // MARK: Reads

    private func records(_ sql: String, bind: (OpaquePointer) -> Void = { _ in }) -> [MemoryNoteRecord] {
        guard let statement = db.prepare(sql) else { return [] }
        defer { sqlite3_finalize(statement) }
        bind(statement)
        var result: [MemoryNoteRecord] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let text = db.columnText(statement, 0),
                  let record = try? decoder.decode(MemoryNoteRecord.self, from: Data(text.utf8))
            else { continue }
            result.append(record)
        }
        return result
    }

    func allRecords() -> [MemoryNoteRecord] {
        records("SELECT record FROM notes ORDER BY path")
    }

    /// Records of the given folder classes only, filtered in SQL so the
    /// others are never decoded (review skips the cold half of a vault).
    func records(classes: Set<MemoryFolderClass>) -> [MemoryNoteRecord] {
        guard !classes.isEmpty else { return [] }
        // Enum raw values only, never caller text, so they are safe inline.
        let list = classes.map { "'\($0.rawValue)'" }.sorted().joined(separator: ",")
        return records("SELECT record FROM notes WHERE folder_class IN (\(list)) ORDER BY path")
    }

    /// Live (not archived or superseded) records of the given kinds, plus
    /// the note at `path`, in the given classes: what `memory.context` reads
    /// besides the ranking, without decoding the whole vault.
    func liveRecords(kinds: [String], orPath path: String, classes: Set<MemoryFolderClass>) -> [MemoryNoteRecord] {
        guard !classes.isEmpty else { return [] }
        // Enum raw values only, never caller text, so they are safe inline.
        let classList = classes.map { "'\($0.rawValue)'" }.sorted().joined(separator: ",")
        let kindList = kinds.map { "'" + $0.replacingOccurrences(of: "'", with: "''") + "'" }.joined(separator: ",")
        return records("""
            SELECT record FROM notes WHERE folder_class IN (\(classList)) AND status NOT IN ('archived', 'superseded')
            AND (kind IN (\(kindList)) OR path = ?) ORDER BY path
            """) { self.db.bindText($0, 1, path) }
    }

    func projectNotes(slug: String, domain: String?) -> [MemoryNoteRecord] {
        records("""
            SELECT record FROM notes
            WHERE path IN (
                SELECT path FROM notes WHERE json_extract(record, '$.scope') = ?
                UNION SELECT src_path FROM links WHERE target_key = ?
            ) AND status = 'active' AND is_hub = 0 AND folder_class = ?
            """) { statement in
                db.bindText(statement, 1, "project:" + slug)
                db.bindText(statement, 2, slug)
                db.bindText(statement, 3, (domain == nil ? MemoryFolderClass.normal : .segregated).rawValue)
            }.filter { $0.domain == domain && ($0.scope == "project:" + slug || $0.entityKeys.contains(slug)) }
    }

    func record(path: String) -> MemoryNoteRecord? {
        records("SELECT record FROM notes WHERE path = ?") { self.db.bindText($0, 1, path) }.first
    }

    /// By id first, then by basename (a note the user wrote without an id).
    func records(handle: String) -> [MemoryNoteRecord] {
        let byID = records("SELECT record FROM notes WHERE id = ?") { self.db.bindText($0, 1, handle) }
        if !byID.isEmpty { return byID }
        return records("SELECT record FROM notes WHERE basename_key = ?") {
            self.db.bindText($0, 1, MemoryMarkdown.linkKey(handle))
        }
    }

    func records(basenameKey: String) -> [MemoryNoteRecord] {
        records("SELECT record FROM notes WHERE basename_key = ?") { self.db.bindText($0, 1, basenameKey) }
    }

    func noteCount() -> Int {
        guard let statement = db.prepare("SELECT COUNT(*) FROM notes") else { return 0 }
        defer { sqlite3_finalize(statement) }
        return sqlite3_step(statement) == SQLITE_ROW ? Int(sqlite3_column_int64(statement, 0)) : 0
    }

    /// Notes of the given folder classes, counted without decoding them.
    func noteCount(classes: Set<MemoryFolderClass>) -> Int {
        guard !classes.isEmpty else { return 0 }
        // Enum raw values only, never caller text, so they are safe inline.
        let list = classes.map { "'\($0.rawValue)'" }.sorted().joined(separator: ",")
        guard let statement = db.prepare("SELECT COUNT(*) FROM notes WHERE folder_class IN (\(list))") else { return 0 }
        defer { sqlite3_finalize(statement) }
        return sqlite3_step(statement) == SQLITE_ROW ? Int(sqlite3_column_int64(statement, 0)) : 0
    }

    func chunks(path: String) -> [MemoryChunk] {
        guard let statement = db.prepare("SELECT ordinal, heading, text FROM chunks WHERE path = ? ORDER BY ordinal") else { return [] }
        defer { sqlite3_finalize(statement) }
        db.bindText(statement, 1, path)
        var result: [MemoryChunk] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            result.append(MemoryChunk(
                ordinal: Int(sqlite3_column_int(statement, 0)),
                heading: db.columnText(statement, 1) ?? "",
                text: db.columnText(statement, 2) ?? ""
            ))
        }
        return result
    }

    func outgoingLinkKeys(path: String) -> [String] {
        guard let statement = db.prepare("SELECT target_key FROM links WHERE src_path = ?") else { return [] }
        defer { sqlite3_finalize(statement) }
        db.bindText(statement, 1, path)
        var result: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let key = db.columnText(statement, 0) { result.append(key) }
        }
        return result
    }

    func backlinkPaths(targetKey: String) -> [String] {
        guard let statement = db.prepare("SELECT DISTINCT src_path FROM links WHERE target_key = ?") else { return [] }
        defer { sqlite3_finalize(statement) }
        db.bindText(statement, 1, targetKey)
        var result: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let path = db.columnText(statement, 0) { result.append(path) }
        }
        return result
    }

    /// FTS5 trigram over chunk text, headings and titles. Each whitespace
    /// term of three or more characters is a quoted substring, OR-ed.
    /// `classes` limits the folder classes a hit may come from; `statuses`
    /// and `kind`, when given, are applied in SQL too, so they act before
    /// `limit` rather than after it. `offset` pages through the ranking.
    func lexical(
        query: String,
        classes: Set<MemoryFolderClass>,
        statuses: Set<MemoryNoteStatus>? = nil,
        kind: String? = nil,
        limit: Int,
        offset: Int = 0,
        wrapupScope: String? = nil,
        wrapupDomain: String? = nil
    ) -> [MemoryChunkHit] {
        let terms = Self.ftsTerms(query)
        guard !terms.isEmpty, !classes.isEmpty, statuses?.isEmpty != true else { return [] }
        let match = terms.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
            .joined(separator: " OR ")
        let classList = classes.map { "'\($0.rawValue)'" }.joined(separator: ",")
        // Enum raw values only, never caller text, so they are safe inline.
        let statusClause = statuses.map { set in
            " AND n.status IN (" + set.map { "'\($0.rawValue)'" }.sorted().joined(separator: ",") + ")"
        } ?? ""
        let kindClause = kind == nil ? "" : " AND n.kind = ?"
        let domainClause = wrapupDomain == nil ? "" : " AND instr(n.path, ?) = 1"
        let scopeClause = wrapupScope == nil ? "" : " AND n.is_hub = 0 AND json_extract(n.record, '$.scope') = ?"
        let sql = """
            SELECT c.path, c.ordinal, c.heading, c.text, bm25(chunk_fts, 4.0, 2.0, 1.0) AS score
            FROM chunk_fts JOIN chunks c ON c.rowid = chunk_fts.rowid
            JOIN notes n ON n.path = c.path
            WHERE chunk_fts MATCH ? AND n.folder_class IN (\(classList))\(statusClause)\(kindClause)\(domainClause)\(scopeClause)
            ORDER BY score, c.path, c.ordinal LIMIT ? OFFSET ?
            """
        guard let statement = db.prepare(sql) else { return [] }
        defer { sqlite3_finalize(statement) }
        var position: Int32 = 1
        db.bindText(statement, position, match)
        position += 1
        if let kind {
            db.bindText(statement, position, kind)
            position += 1
        }
        if let wrapupDomain {
            db.bindText(statement, position, wrapupDomain + "/")
            position += 1
        }
        if let wrapupScope {
            db.bindText(statement, position, wrapupScope)
            position += 1
        }
        sqlite3_bind_int(statement, position, Int32(limit))
        sqlite3_bind_int(statement, position + 1, Int32(max(0, offset)))
        var hits: [MemoryChunkHit] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            hits.append(MemoryChunkHit(
                path: db.columnText(statement, 0) ?? "",
                ordinal: Int(sqlite3_column_int(statement, 1)),
                heading: db.columnText(statement, 2) ?? "",
                text: db.columnText(statement, 3) ?? "",
                rank: sqlite3_column_double(statement, 4)
            ))
        }
        return hits
    }

    /// The names a note is found by with title weight: its title, tags,
    /// aliases, the hubs its `entities` name, and a hub's own slug.
    static func searchNames(of note: MemoryParsedNote) -> String {
        searchNameList(of: note).joined(separator: " ")
    }

    /// The same names, one per element.
    static func searchNameList(of note: MemoryParsedNote) -> [String] {
        let entityNames = note.entities.compactMap { MemoryMarkdown.frontMatterLink($0)?.key ?? MemoryMarkdown.linkKey($0) }
        return [note.title] + note.tags + note.aliases + entityNames + (note.isHub ? [note.basename] : [])
    }

    /// The notes containing one analysed term, with whether they contain it
    /// in the title column (title, tags, aliases, entities). A term of three
    /// or more characters is a trigram substring; a shorter one a token of
    /// the word/bigram table. Filters apply in SQL, as in `lexical`.
    /// `cap` stops counting there: a term in more notes than that is common
    /// (§ 6), and its exact count and full set are not needed — so a word in
    /// half the vault costs no more than one in `cap` notes.
    func notesMatching(
        term: MemoryQueryTerm,
        classes: Set<MemoryFolderClass>,
        statuses: Set<MemoryNoteStatus>,
        kind: String?,
        cap: Int? = nil,
        compoundRowBound: Int? = nil
    ) -> (all: Set<String>, inTitle: Set<String>, common: Bool) {
        guard !classes.isEmpty, !statuses.isEmpty, term.text.count >= 2 else { return ([], [], false) }
        let table = term.usesTrigram ? "chunk_fts" : "chunk_bigram"
        let phrase = term.matchExpression
        // Enum raw values only, never caller text, so they are safe inline.
        let classList = classes.map { "'\($0.rawValue)'" }.sorted().joined(separator: ",")
        let statusList = statuses.map { "'\($0.rawValue)'" }.sorted().joined(separator: ",")
        let kindClause = kind == nil ? "" : " AND n.kind = ?"
        if term.isCompound {
            let bound = compoundRowBound ?? cap.map { max($0 * Self.compoundRowsPerNote, Self.compoundMinimumRows) }
            return verifiedNotes(term: term, phrase: phrase, classList: classList, statusList: statusList,
                                 kindClause: kindClause, kind: kind, cap: cap, rowBound: bound)
        }
        func paths(_ match: String) -> Set<String> {
            let sql = """
                SELECT DISTINCT c.path FROM \(table) JOIN chunks c ON c.rowid = \(table).rowid
                JOIN notes n ON n.path = c.path
                WHERE \(table) MATCH ? AND n.folder_class IN (\(classList)) AND n.status IN (\(statusList))\(kindClause)
                \(cap.map { " LIMIT \(max(1, $0))" } ?? "")
                """
            guard let statement = db.prepare(sql) else { return [] }
            defer { sqlite3_finalize(statement) }
            db.bindText(statement, 1, term.usesTrigram ? match : "{title heading text} : (" + match + ")")
            if let kind { db.bindText(statement, 2, kind) }
            var result = Set<String>()
            while sqlite3_step(statement) == SQLITE_ROW {
                if let path = db.columnText(statement, 0) { result.insert(path) }
            }
            return result
        }
        let all = paths(phrase)
        guard !all.isEmpty else { return ([], [], false) }
        // A common term (count reached the cap) cannot make a note relevant;
        // its title set would only refine an estimate, so it is not read.
        if let cap, all.count >= cap { return (all, [], true) }
        return (all, paths("title : " + phrase), false)
    }

    /// A compound term's verification reads at most `cap × this` hit rows
    /// (at least `compoundMinimumRows`); a term with more unverified hits
    /// than that is common, so a flood of separator-blind phrase hits costs
    /// bounded work.
    static let compoundRowsPerNote = 10
    static let compoundMinimumRows = 500

    /// A compound term's notes, each word-index hit checked against the
    /// chunk's literal names, heading and text with the coverage matcher, so
    /// `v2: 0 pending` does not count for `v2.0`. Counting stops at `cap`
    /// verified notes, as for any term.
    private func verifiedNotes(
        term: MemoryQueryTerm, phrase: String, classList: String, statusList: String,
        kindClause: String, kind: String?, cap: Int?, rowBound: Int?
    ) -> (all: Set<String>, inTitle: Set<String>, common: Bool) {
        let sql = """
            SELECT c.path, f.title, f.heading, f.text FROM chunk_bigram
            JOIN chunks c ON c.rowid = chunk_bigram.rowid
            JOIN chunk_fts f ON f.rowid = chunk_bigram.rowid
            JOIN notes n ON n.path = c.path
            WHERE chunk_bigram MATCH ? AND n.folder_class IN (\(classList)) AND n.status IN (\(statusList))\(kindClause)
            \(rowBound.map { " LIMIT \(max(1, $0))" } ?? "")
            """
        guard let statement = db.prepare(sql) else { return ([], [], false) }
        defer { sqlite3_finalize(statement) }
        db.bindText(statement, 1, "{title heading text} : (" + phrase + ")")
        if let kind { db.bindText(statement, 2, kind) }
        var all = Set<String>()
        var inTitle = Set<String>()
        var rows = 0
        while sqlite3_step(statement) == SQLITE_ROW {
            rows += 1
            guard let path = db.columnText(statement, 0) else { continue }
            if let cap, all.count >= cap { return (all, inTitle, true) }
            if all.contains(path) && inTitle.contains(path) { continue }
            func has(_ column: Int32) -> Bool {
                MemoryQueryAnalyzer.matches(term, inUTF8: Array((db.columnText(statement, column) ?? "").lowercased().utf8))
            }
            if !inTitle.contains(path), has(1) {
                inTitle.insert(path)
                all.insert(path)
            } else if !all.contains(path), has(2) || has(3) {
                all.insert(path)
            }
        }
        if let cap, all.count >= cap { return (all, inTitle, true) }
        // The row bound was reached before the hits ran out: too many to
        // verify cheaply, so the term is common.
        if let rowBound, rows >= rowBound { return (all, inTitle, true) }
        return (all, inTitle, false)
    }

    /// The notes holding one term that a request may return, with every
    /// filter it can state in SQL applied before `limit`: folder class,
    /// status, kind, domains (by the path's first folder), a front-matter
    /// scope, and a project (its scope, its hub's basename, or a link to it —
    /// a superset of the record's `entities`, checked exactly afterwards).
    /// Unlike `notesMatching`, never capped at the common threshold.
    func candidateNotes(
        term: MemoryQueryTerm, filter: MemoryCandidateFilter, limit: Int?
    ) -> (all: Set<String>, inTitle: Set<String>) {
        guard !filter.classes.isEmpty, !filter.statuses.isEmpty, term.text.count >= 2 else { return ([], []) }
        let phrase = term.matchExpression
        let all = candidatePaths(term: term, match: phrase, filter: filter, limit: limit)
        guard !all.isEmpty else { return ([], []) }
        return (all, candidatePaths(term: term, match: "title : " + phrase, filter: filter, limit: limit))
    }

    func candidatePaths(
        term: MemoryQueryTerm, match: String, filter: MemoryCandidateFilter, limit: Int?, hubsOnly: Bool = false
    ) -> Set<String> {
        let table = term.usesTrigram ? "chunk_fts" : "chunk_bigram"
        let expression = term.usesTrigram ? match : "{title heading text} : (" + match + ")"
        return candidatePaths(table: table, match: expression, filter: filter, limit: limit, hubsOnly: hubsOnly)
    }

    // A lookup may verify at most three times the minimum measurement
    // budget (40), rounded up to allow 32 selective phrase candidates first.
    static let namePhraseCandidateLimit = 128

    func namePhrasePaths(_ phrases: [MemoryNamePhrase], filter: MemoryCandidateFilter, hubsOnly: Bool = false) -> Set<String> {
        var paths = Set<String>()
        let tokenSets = phrases.map { Self.nameTokens($0.text) }.filter { !$0.isEmpty }
        // A conjunction is selective for a query found inside a name.
        // Leave the rest of the fixed pool for names inside the query.
        for tokens in tokenSets.prefix(4) {
            let match = "name_trigrams : (" + tokens.prefix(32).joined(separator: " AND ") + ")"
            paths.formUnion(candidatePaths(table: "chunk_bigram", match: match, filter: filter, limit: 8, hubsOnly: hubsOnly))
        }
        let tokens = Set(tokenSets.joined()).sorted().prefix(128)
        if !tokens.isEmpty {
            let match = "name_trigrams : (" + tokens.joined(separator: " OR ") + ")"
            paths.formUnion(candidatePaths(
                table: "chunk_bigram", match: match, filter: filter,
                limit: Self.namePhraseCandidateLimit - paths.count, hubsOnly: hubsOnly
            ))
        }
        return paths
    }

    private static func nameTokens(_ text: String) -> [String] {
        MemoryQueryAnalyzer.nameTrigramTokens(text).sorted()
    }

    /// Read only the name fields in one indexed SQL lookup. Swift never
    /// decodes a full note record just to reject a trigram candidate.
    func phraseNames(paths: Set<String>) -> [String: [String]] {
        guard !paths.isEmpty else { return [:] }
        let placeholders = Array(repeating: "?", count: paths.count).joined(separator: ",")
        guard let statement = db.prepare("""
            SELECT path, json_extract(record, '$.title'), json_extract(record, '$.aliases'),
                   CASE WHEN is_hub = 1 THEN basename_key END
            FROM notes WHERE path IN (\(placeholders))
            """) else { return [:] }
        defer { sqlite3_finalize(statement) }
        for (offset, path) in paths.enumerated() { db.bindText(statement, Int32(offset + 1), path) }
        var names: [String: [String]] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let path = db.columnText(statement, 0) else { continue }
            let aliases = db.columnText(statement, 2).flatMap {
                try? decoder.decode([String].self, from: Data($0.utf8))
            } ?? []
            names[path] = [db.columnText(statement, 1), db.columnText(statement, 3)].compactMap { $0 } + aliases
        }
        return names
    }

    private func candidatePaths(
        table: String, match: String, filter: MemoryCandidateFilter, limit: Int?, hubsOnly: Bool
    ) -> Set<String> {
        guard !filter.classes.isEmpty, !filter.statuses.isEmpty else { return [] }
        // Enum raw values only, never caller text, so they are safe inline.
        let classList = filter.classes.map { "'\($0.rawValue)'" }.sorted().joined(separator: ",")
        let statusList = filter.statuses.map { "'\($0.rawValue)'" }.sorted().joined(separator: ",")
        var clauses: [String] = []
        var binds: [String] = []
        func prefix(_ domain: String) -> String { domain + "/" }
        if let kind = filter.kind {
            clauses.append("n.kind = ?")
            binds.append(kind)
        }
        if let only = filter.onlyDomain {
            clauses.append("n.folder_class = 'segregated' AND substr(n.path, 1, length(?)) = ?")
            binds += [prefix(only), prefix(only)]
        }
        for excluded in filter.excludedDomains.sorted() {
            clauses.append("NOT (n.folder_class = 'segregated' AND substr(n.path, 1, length(?)) = ?)")
            binds += [prefix(excluded), prefix(excluded)]
        }
        if filter.restrictDomains {
            if let allowed = filter.allowedDomain {
                clauses.append("(n.folder_class != 'segregated' OR substr(n.path, 1, length(?)) = ?)")
                binds += [prefix(allowed), prefix(allowed)]
            } else {
                clauses.append("n.folder_class != 'segregated'")
            }
        }
        if let scope = filter.frontMatterScope {
            clauses.append("json_extract(n.record, '$.scope') = ?")
            binds.append(scope)
        }
        if let project = filter.projectSlug {
            clauses.append("""
                (json_extract(n.record, '$.scope') = ? OR n.basename_key = ?
                 OR EXISTS (SELECT 1 FROM links l WHERE l.src_path = n.path AND l.target_key = ?))
                """)
            binds += ["project:" + project, project, project]
        }
        if hubsOnly { clauses.append("n.is_hub = 1") }
        let extra = clauses.map { " AND " + $0 }.joined()
        let sql = """
            SELECT DISTINCT c.path FROM \(table) JOIN chunks c ON c.rowid = \(table).rowid
            JOIN notes n ON n.path = c.path
            WHERE \(table) MATCH ? AND n.folder_class IN (\(classList)) AND n.status IN (\(statusList))\(extra)
            \(limit.map { " LIMIT \(max(1, $0))" } ?? "")
            """
        guard let statement = db.prepare(sql) else { return [] }
        defer { sqlite3_finalize(statement) }
        db.bindText(statement, 1, match)
        for (offset, value) in binds.enumerated() { db.bindText(statement, Int32(offset + 2), value) }
        var result = Set<String>()
        while sqlite3_step(statement) == SQLITE_ROW {
            if let path = db.columnText(statement, 0) { result.insert(path) }
        }
        return result
    }

    /// Notes of the given classes and statuses: the corpus document
    /// frequencies are measured against.
    func noteCount(classes: Set<MemoryFolderClass>, statuses: Set<MemoryNoteStatus>) -> Int {
        guard !classes.isEmpty, !statuses.isEmpty else { return 0 }
        let classList = classes.map { "'\($0.rawValue)'" }.sorted().joined(separator: ",")
        let statusList = statuses.map { "'\($0.rawValue)'" }.sorted().joined(separator: ",")
        guard let statement = db.prepare(
            "SELECT COUNT(*) FROM notes WHERE folder_class IN (\(classList)) AND status IN (\(statusList))"
        ) else { return 0 }
        defer { sqlite3_finalize(statement) }
        return sqlite3_step(statement) == SQLITE_ROW ? Int(sqlite3_column_int64(statement, 0)) : 0
    }

    /// Whitespace terms of three or more characters. The write pipeline's
    /// neighbour lookup still uses it; retrieval uses `MemoryQueryAnalyzer`.
    static func ftsTerms(_ query: String) -> [String] {
        query.split(whereSeparator: { $0.isWhitespace })
            .map { String($0).trimmingCharacters(in: .punctuationCharacters) }
            .filter { $0.count >= 3 }
    }

    // MARK: Embeddings (the semantic stage's storage; empty without a provider)

    func embedding(chunkPath: String, ordinal: Int, model: String) -> [Float]? {
        guard let statement = db.prepare("""
            SELECT e.vector FROM embeddings e JOIN chunks c ON c.rowid = e.chunk_rowid
            WHERE c.path = ? AND c.ordinal = ? AND e.model = ?
            """) else { return nil }
        defer { sqlite3_finalize(statement) }
        db.bindText(statement, 1, chunkPath)
        sqlite3_bind_int(statement, 2, Int32(ordinal))
        db.bindText(statement, 3, model)
        guard sqlite3_step(statement) == SQLITE_ROW, let blob = sqlite3_column_blob(statement, 0) else { return nil }
        let count = Int(sqlite3_column_bytes(statement, 0)) / MemoryLayout<Float>.size
        return Array(UnsafeBufferPointer(start: blob.assumingMemoryBound(to: Float.self), count: count))
    }

    func storeEmbedding(chunkPath: String, ordinal: Int, model: String, vector: [Float]) {
        guard let statement = db.prepare("""
            INSERT OR REPLACE INTO embeddings (chunk_rowid, model, vector)
            SELECT rowid, ?, ? FROM chunks WHERE path = ? AND ordinal = ?
            """) else { return }
        defer { sqlite3_finalize(statement) }
        db.bindText(statement, 1, model)
        vector.withUnsafeBytes { buffer in
            _ = sqlite3_bind_blob(statement, 2, buffer.baseAddress, Int32(buffer.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        db.bindText(statement, 3, chunkPath)
        sqlite3_bind_int(statement, 4, Int32(ordinal))
        sqlite3_step(statement)
    }
}
