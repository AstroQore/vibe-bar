import Foundation

/// One term retrieval looks for (`docs/memory-engine.md` § 6, query analysis).
struct MemoryQueryTerm: Hashable, Sendable {
    /// Lower-cased.
    let text: String
    /// The concept (one word or one CJK segment of the query) it came from.
    let concept: Int
    /// Its order within the concept, for merging matched pieces back into
    /// the words they came from when an answer names them.
    let position: Int
    let isCJK: Bool
    /// A bigram cut from a CJK segment of four or more characters, or a part
    /// of a hyphenated word: kept after whole words when terms are capped.
    let isPiece: Bool

    var isFallback = false
    var isFallbackTail: Bool { isFallback && position == 1 }

    var isThreeHanWhole: Bool {
        isCJK && !isPiece && text.count == 3 && text.allSatisfy(MemoryQueryAnalyzer.isHan)
    }

    var fallbackBigrams: [Self] {
        guard isThreeHanWhole else { return [] }
        let characters = Array(text)
        return (0...1).map {
            Self(text: String(characters[$0...$0 + 1]), concept: concept, position: $0,
                 isCJK: true, isPiece: true, isFallback: true)
        }
    }

    /// A CJK term of three or more characters goes through the trigram
    /// index (substring). Every other term goes through the word/bigram
    /// index: a two-character CJK term as a bigram, a Latin term as words —
    /// the same word-start rule the coverage matcher applies, so document
    /// frequencies never count `dot` inside `anecdote`.
    var usesTrigram: Bool { isCJK && text.count >= 3 }

    /// A Latin term whose words are joined by `-`, `_` or `.` (`v2.0`,
    /// `re-login`): the word index matches it as a phrase, blind to the
    /// separator, so its hits are checked against the literal text before
    /// they count (`MemoryIndexDatabase.notesMatching`).
    var isCompound: Bool { !isCJK && text.contains { $0 == "-" || $0 == "_" || $0 == "." } }

    /// The FTS5 query for this term in its table. A Latin term is its words
    /// (split where `-`, `_`, `.` join them) as one phrase, the last word a
    /// prefix when the term has three or more characters (a word start), and
    /// whole when it has two (`ci`).
    var matchExpression: String {
        if usesTrigram || isCJK { return "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        let words = text.split(whereSeparator: { !MemoryQueryAnalyzer.isWordCharacter($0) }).map(String.init)
        let phrase = "\"" + words.joined(separator: " ").replacingOccurrences(of: "\"", with: "\"\"") + "\""
        return text.count > 2 ? phrase + "*" : phrase
    }
}

/// Compacted name text and the word breaks removed while compacting it.
struct MemoryNamePhrase {
    let original: String
    let text: String
    let wordBreaks: Set<Int>
    let hasWords: Bool

    init(_ raw: String) {
        original = raw.precomposedStringWithCanonicalMapping.lowercased()
        var characters: [Character] = []
        var breaks = Set<Int>()
        var separated = false
        for char in original {
            if char.isWhitespace || char.isPunctuation {
                separated = true
                continue
            }
            if separated, let last = characters.last, MemoryQueryAnalyzer.isWordCharacter(last),
               MemoryQueryAnalyzer.isWordCharacter(char) {
                breaks.insert(characters.count)
            }
            characters.append(char)
            separated = false
        }
        text = String(characters)
        wordBreaks = breaks
        hasWords = characters.contains(where: MemoryQueryAnalyzer.isWordCharacter)
    }

    func contains(_ other: Self) -> Bool {
        if !other.hasWords { return text.contains(other.text) }
        func boundary(_ index: String.Index) -> Bool {
            if index == text.startIndex || index == text.endIndex { return true }
            return wordBreaks.contains(text.distance(from: text.startIndex, to: index))
                || !MemoryQueryAnalyzer.isWordCharacter(text[text.index(before: index)])
                || !MemoryQueryAnalyzer.isWordCharacter(text[index])
        }
        var start = text.startIndex
        while let range = text.range(of: other.text, options: .literal, range: start..<text.endIndex) {
            if boundary(range.lowerBound), boundary(range.upperBound) {
                let offset = text.distance(from: text.startIndex, to: range.lowerBound)
                let end = offset + other.text.count
                let internalBreaks = Set(wordBreaks.lazy.filter { $0 > offset && $0 < end }.map { $0 - offset })
                if internalBreaks == other.wordBreaks { return true }
            }
            start = text.index(after: range.lowerBound)
        }
        return false
    }
}

/// A query cut into terms, grouped by the concept each came from.
struct MemoryQueryAnalysis: Sendable {
    let terms: [MemoryQueryTerm]
    /// Display text per concept, by concept index.
    let concepts: [String]
    /// How many words each concept stands for: 1 for a word or a CJK
    /// segment of up to three characters; half the length of a longer CJK
    /// segment (Chinese words are mostly two characters), so 记忆系统召回
    /// weighs like the three words it is, not like one.
    let conceptSizes: [Double]

    var isEmpty: Bool { terms.isEmpty }

    func size(ofConcept concept: Int) -> Double {
        concept < conceptSizes.count ? conceptSizes[concept] : 1
    }
}

/// Deterministic query analysis for retrieval without a model.
///
/// A query (often a whole sentence, Chinese or English) is cut into the
/// words that can tell notes apart:
///
/// 1. Lower-case. Split on whitespace and every punctuation or symbol
///    character, ASCII and CJK full-width alike, and wherever CJK and
///    non-CJK text meet. `-`, `_` and `.` stay inside a Latin word
///    (`re-login`, `subsystem-3`, `agents.md`); its parts of three or more
///    characters are added as pieces of the same concept.
/// 2. Latin words: English stopwords and generic request words
///    (`englishStopwords`) are dropped; words of two or more characters are
///    kept (`ci`, `ui`, `mba`).
/// 3. CJK runs: cut at function characters (`cjkFunctionCharacters`) and
///    filler words (`cjkFillers`), except inside a protected word
///    (`cjkProtectedWords`, e.g. 会话 or 功能, which contain 会 and 能).
///    A segment of two or three characters is one term; a longer one becomes
///    its overlapping bigrams (记忆系统 → 记忆, 忆系, 系统), since Chinese
///    words are mostly two characters and a long run rarely occurs verbatim.
///    Single characters are dropped.
/// 4. Duplicates are dropped; at most `analysisCap` terms are returned,
///    whole words first. Retrieval drops terms no note contains and keeps
///    the `MemoryRetrievalOptions.maxTerms` most specific (lowest document
///    frequency) of the rest.
enum MemoryQueryAnalyzer {
    static let analysisCap = 32

    /// Single characters that glue words together in Chinese and carry no
    /// topic on their own. Reviewed list; a word that contains one of them
    /// and must survive goes in `cjkProtectedWords`.
    static let cjkFunctionCharacters: Set<Character> = [
        "的", "了", "是", "在", "和", "与", "及", "或", "把", "被", "给", "我", "你", "他", "她", "它", "们",
        "这", "那", "吗", "呢", "吧", "啊", "也", "都", "就", "还", "要", "会", "能", "让", "为", "对", "从",
        "到", "并", "而", "但", "又", "很", "再", "等", "不", "没", "请", "嘛", "呀", "哦"
    ]

    /// Filler words of two or more characters: request phrasing, pronouns,
    /// connectives and time deixis (今日, 昨天, 本周). Reviewed list; matched
    /// longest first.
    static let cjkFillers: [String] = [
        "为什么", "有没有", "是不是", "能不能", "要不要", "怎么样", "一下子",
        "怎么", "什么", "为啥", "一下", "看看", "看下", "一个", "这个", "那个", "是否", "现在", "然后",
        "还是", "可以", "需要", "我们", "你们", "检查", "确认", "帮我", "如何", "哪些", "哪个", "哪里",
        "一些", "如果", "因为", "所以", "但是", "已经", "应该", "之后", "之前", "时候", "这些", "那些",
        "这样", "那样", "这里", "那里", "里面", "一起", "一直", "其实", "比如", "以及", "或者", "并且",
        "而且", "然而", "麻烦", "告诉", "知道", "觉得", "好像", "似乎", "目前", "当前", "相关",
        // Time deixis: says when the task is asked, not what it is about.
        // Only words that do not start a common word (本周报, 本月报, 今年报
        // and 明日方舟 would lose 周报, 月报, 年报, 明日), since fillers
        // match as prefixes inside a CJK run.
        "今日", "今天", "昨天", "明天", "刚刚", "刚才", "今晚", "今早"
    ].sorted { $0.count > $1.count }

    /// Words that contain a function character and must not be cut there
    /// (会话 holds 会, 功能 holds 能). Reviewed list; matched longest first,
    /// before fillers and function characters.
    static let cjkProtectedWords: [String] = [
        "会话", "会议", "会员", "机会", "社会", "学会", "开会", "对话", "对比", "对齐", "对象", "对应", "相对",
        "绝对", "针对", "面对", "反对", "功能", "性能", "能力", "智能", "可能", "技能", "效能", "能耗", "能源",
        "本能", "并发", "并行", "合并", "其他", "他人", "重要", "主要", "要求", "要点", "摘要", "概要", "必要",
        "要素", "存在", "在线", "行为", "作为", "认为", "成为", "视为", "为止", "等待", "等级", "平等",
        "相等", "到期", "达到", "得到", "收到", "到位", "做到", "直到", "到达", "遇到", "用到", "找到", "看到",
        "提到", "拿到", "回到", "了解", "还原", "退还", "偿还", "就绪", "成就", "首都", "参与", "给定", "交给",
        "发给", "从属", "自从", "和解", "总和", "柔和", "不同", "不足", "再次", "再生", "而言",
        "进而", "因而", "从而", "自我", "他们", "它们", "其它", "对外", "对内", "不变", "不可用"
    ].sorted { $0.count > $1.count }

    /// English stopwords and generic request words. Reviewed list.
    static let englishStopwords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "nor", "for", "with", "without", "to", "of", "in", "on", "at", "by",
        "from", "into", "onto", "about", "as", "is", "are", "was", "were", "be", "been", "being", "am", "it", "its",
        "this", "that", "these", "those", "there", "here", "why", "how", "what", "when", "where", "which", "who",
        "whom", "whose", "check", "look", "please", "task", "need", "needs", "want", "wants", "make", "do", "does",
        "did", "done", "doing", "can", "could", "should", "would", "will", "shall", "may", "might", "must", "get",
        "got", "let", "see", "try", "me", "my", "mine", "we", "our", "us", "you", "your", "he", "she", "they",
        "them", "their", "his", "her", "not", "no", "yes", "if", "then", "than", "so", "also", "just", "only",
        "all", "any", "some", "more", "most", "very", "again", "now", "up", "out", "find", "show", "tell", "help",
        "such", "each", "every", "other", "else", "one", "ones", "thing", "things", "stuff", "way", "ok",
        "okay", "hi", "hey", "thanks", "thank", "i", "im", "ive", "dont", "doesnt", "isnt", "via", "per"
    ]

    // MARK: Characters

    static func isCJK(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        return isCJK(scalar: scalar.value)
    }

    static func isHan(_ character: Character) -> Bool {
        guard let value = character.unicodeScalars.first?.value else { return false }
        return switch value {
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x2EE5F, 0x30000...0x323AF: true
        default: false
        }
    }

    static func isCJK(scalar value: UInt32) -> Bool {
        switch value {
        case 0x4E00...0x9FFF, 0x3400...0x4DBF, 0x20000...0x2A6DF, 0x2A700...0x2EBEF, 0xF900...0xFAFF,
             0x3040...0x309F, 0x30A0...0x30FF, 0xAC00...0xD7AF:
            return true
        default:
            return false
        }
    }

    /// A letter or digit outside the CJK blocks.
    static func isWordCharacter(_ character: Character) -> Bool {
        (character.isLetter || character.isNumber) && !isCJK(character)
    }

    private static let connectors: Set<Character> = ["-", "_", "."]

    // MARK: Analysis

    static func analyze(_ query: String) -> MemoryQueryAnalysis {
        var terms: [MemoryQueryTerm] = []
        var concepts: [String] = []
        var sizes: [Double] = []
        var seen = Set<String>()

        func addConcept(display: String, pieces: [(String, Bool, Bool)], size: Double = 1) {
            let concept = concepts.count
            var added = false
            for (position, (text, isCJK, isPiece)) in pieces.enumerated() where !seen.contains(text) {
                seen.insert(text)
                terms.append(MemoryQueryTerm(text: text, concept: concept, position: position, isCJK: isCJK, isPiece: isPiece))
                added = true
            }
            if added {
                concepts.append(display)
                sizes.append(size)
            }
        }

        for token in tokens(query.lowercased()) {
            if token.isCJK {
                for segment in segments(ofCJKRun: token.text) {
                    let characters = Array(segment)
                    if characters.count <= 3 {
                        addConcept(display: segment, pieces: [(segment, true, false)])
                    } else {
                        let bigrams = (0..<(characters.count - 1)).map { String(characters[$0...$0 + 1]) }
                        addConcept(
                            display: segment, pieces: bigrams.map { ($0, true, true) }, size: Double(characters.count) / 2
                        )
                    }
                }
            } else {
                let word = token.text
                guard word.count >= 2, !englishStopwords.contains(word) else { continue }
                var pieces: [(String, Bool, Bool)] = [(word, false, false)]
                if word.contains(where: { connectors.contains($0) }) {
                    for part in word.split(whereSeparator: { connectors.contains($0) }).map(String.init)
                    where part.count >= 3 && !englishStopwords.contains(part) && part != word {
                        pieces.append((part, false, true))
                    }
                }
                addConcept(display: word, pieces: pieces)
            }
        }
        // Whole words before pieces when the list is too long.
        if terms.count > analysisCap {
            let whole = terms.filter { !$0.isPiece }
            let pieces = terms.filter(\.isPiece)
            let kept = Set((whole + pieces).prefix(analysisCap).map(\.text))
            terms = terms.filter { kept.contains($0.text) }
        }
        return MemoryQueryAnalysis(terms: terms, concepts: concepts, conceptSizes: sizes)
    }

    static func compactName(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping.lowercased().filter { !$0.isWhitespace && !$0.isPunctuation }
    }

    static func namePhrases(_ query: String) -> [MemoryNamePhrase] {
        let full = MemoryNamePhrase(query)
        let runs = full.original.split(whereSeparator: { !isHan($0) })
        var seen = Set<String>()
        return ([full] + runs.map { MemoryNamePhrase(String($0)) }).filter {
            isNamePhrase($0.text) && seen.insert($0.text).inserted
        }
    }

    static func isNamePhrase(_ text: String) -> Bool {
        let count = text.count
        return (count >= 4 && text.contains { $0.isLetter || $0.isNumber })
            || (count == 3 && text.allSatisfy(isHan))
    }

    /// Encode exact trigrams as word tokens, including composed Unicode
    /// characters, without changing the word index's tokenizer.
    static func nameTrigramTokens(_ text: String) -> Set<String> {
        guard isNamePhrase(text) else { return [] }
        let chars = Array(text)
        return Set((0...(chars.count - 3)).map { offset in
            String(chars[offset...offset + 2]).utf8.map { String(Int($0) + 256, radix: 16) }.joined()
        })
    }

    static func matchedNamePhrase(
        in names: [String], phrases: [MemoryNamePhrase], wholeNamesOnly: Bool = false,
        isCommon: (MemoryNamePhrase) -> Bool
    ) -> String? {
        var best: String?
        for name in names {
            let candidate = MemoryNamePhrase(name)
            guard isNamePhrase(candidate.text) else { continue }
            for phrase in phrases {
                let matched: MemoryNamePhrase
                if phrase.contains(candidate) { matched = candidate }
                else if !wholeNamesOnly, candidate.contains(phrase) { matched = phrase }
                else { continue }
                if (matched.text.count, matched.text) > (best?.count ?? 0, best ?? ""), !isCommon(matched) {
                    best = matched.text
                }
            }
        }
        return best
    }

    private struct Token {
        var text: String
        var isCJK: Bool
    }

    /// Maximal runs of CJK characters or of Latin word characters (with
    /// inner connectors); everything else separates.
    private static func tokens(_ text: String) -> [Token] {
        var result: [Token] = []
        var current = ""
        var currentIsCJK = false
        func flush() {
            while let last = current.last, connectors.contains(last) { current.removeLast() }
            if !current.isEmpty { result.append(Token(text: current, isCJK: currentIsCJK)) }
            current = ""
        }
        let characters = Array(text)
        for (offset, character) in characters.enumerated() {
            if isCJK(character) {
                if !currentIsCJK { flush() }
                currentIsCJK = true
                current.append(character)
            } else if isWordCharacter(character) {
                if currentIsCJK { flush() }
                currentIsCJK = false
                current.append(character)
            } else if connectors.contains(character), !currentIsCJK, !current.isEmpty,
                      offset + 1 < characters.count, isWordCharacter(characters[offset + 1]) {
                current.append(character)
            } else {
                flush()
            }
        }
        flush()
        return result
    }

    /// A CJK run cut at fillers and function characters, protected words
    /// kept whole. Segments shorter than two characters are dropped.
    static func segments(ofCJKRun run: String) -> [String] {
        let characters = Array(run)
        var result: [String] = []
        var current = ""
        func flush() {
            if current.count >= 2 { result.append(current) }
            current = ""
        }
        func word(_ list: [String], at index: Int) -> String? {
            list.first { candidate in
                let length = candidate.count
                guard index + length <= characters.count else { return false }
                return String(characters[index..<index + length]) == candidate
            }
        }
        var index = 0
        while index < characters.count {
            if let protected = word(cjkProtectedWords, at: index) {
                current += protected
                index += protected.count
            } else if let filler = word(cjkFillers, at: index) {
                flush()
                index += filler.count
            } else if cjkFunctionCharacters.contains(characters[index]) {
                flush()
                index += 1
            } else {
                current.append(characters[index])
                index += 1
            }
        }
        flush()
        return result
    }

    // MARK: Joined CJK

    /// Whether a Unicode scalar is one of the marks Chinese writing puts
    /// inside a compound (`「家里」群`, `《三体》书`, `“小Q”网关`) or a space
    /// between words: `「」『』“”‘’《》〈〉【】〔〕（）()"'`, space, tab, ideographic
    /// and no-break space. Removed between two CJK characters when a text is
    /// joined. Sentence punctuation (`，。；：！？、`, their ASCII forms) and
    /// line breaks are not marks: they stay boundaries.
    static func isCJKJoinMark(_ value: UInt32) -> Bool {
        switch value {
        case 0x300C, 0x300D, 0x300E, 0x300F, // 「」『』
             0x201C, 0x201D, 0x2018, 0x2019, // “”‘’
             0x300A, 0x300B, 0x3008, 0x3009, // 《》〈〉
             0x3010, 0x3011, 0x3014, 0x3015, // 【】〔〕
             0xFF08, 0xFF09, 0x28, 0x29,     // （）()
             0x22, 0x27,                     // " '
             0x2A, 0x60,                     // * ` (Markdown **bold**, `code`)
             0x20, 0x09, 0x3000, 0xA0:       // space, tab, ideographic space, no-break space
            return true
        default:
            return false
        }
    }

    /// How many CJK characters on each side of a join the joined spans keep:
    /// enough for any query term (at most three CJK characters) that crosses
    /// the join.
    static let cjkJoinContext = 2

    /// The joined CJK form of a text, as only the places it differs from the
    /// text itself: wherever a run of join marks (`isCJKJoinMark`) stands
    /// between two CJK characters, it is removed, and the joined characters
    /// around it (up to `cjkJoinContext` on each side, windows that touch
    /// merged) are emitted, one span per line. `微信「家里」群（wxId …）` gives
    /// `微信家里群`; a text with no such join gives "". Every span is CJK only,
    /// so it adds nothing a Latin term can match, and it repeats only the few
    /// characters around each join, so term counts barely move. The index
    /// appends it to each column and the coverage matcher to each field, so a
    /// CJK term matches across the marks in both (`docs/memory-engine.md` § 6).
    static func cjkJoinedSpans(_ text: String) -> String {
        String(decoding: cjkJoinedSpans(utf8: Array(text.utf8)), as: UTF8.self)
    }

    /// `text` with its joined CJK spans after a line break, for an index
    /// column; `text` itself when it has none.
    static func withCJKJoinedSpans(_ text: String) -> String {
        let spans = cjkJoinedSpans(text)
        return spans.isEmpty ? text : text + "\n" + spans
    }

    /// The same on UTF-8 bytes, `text` itself followed by a line break and
    /// its spans, for the coverage matcher's fields.
    static func withCJKJoinedSpans(utf8 text: [UInt8]) -> [UInt8] {
        let spans = cjkJoinedSpans(utf8: text)
        return spans.isEmpty ? text : text + [0x0A] + spans
    }

    /// `cjkJoinedSpans` on UTF-8 bytes, decoded by hand: it runs over every
    /// chunk when indexing and every measured note when searching, so it
    /// skips ASCII outside a CJK run and never breaks graphemes.
    static func cjkJoinedSpans(utf8 bytes: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        // The CJK characters of the current run, as byte ranges of `bytes`.
        var run: [Range<Int>] = []
        // Positions in `run` a join falls before.
        var joins: [Int] = []
        var marksAfterRun = false
        func flush() {
            defer {
                run.removeAll(keepingCapacity: true)
                joins.removeAll(keepingCapacity: true)
                marksAfterRun = false
            }
            guard !joins.isEmpty else { return }
            var windows: [Range<Int>] = []
            for join in joins {
                let window = max(0, join - cjkJoinContext)..<min(run.count, join + cjkJoinContext)
                if let last = windows.last, window.lowerBound <= last.upperBound {
                    windows[windows.count - 1] = last.lowerBound..<max(last.upperBound, window.upperBound)
                } else {
                    windows.append(window)
                }
            }
            for window in windows {
                if !out.isEmpty { out.append(0x0A) }
                for character in run[window] { out.append(contentsOf: bytes[character]) }
            }
        }
        let count = bytes.count
        var index = 0
        while index < count {
            let lead = bytes[index]
            if lead < 0x80 {
                if !run.isEmpty {
                    if isCJKJoinMark(UInt32(lead)) { marksAfterRun = true } else { flush() }
                }
                index += 1
                continue
            }
            let length = lead >= 0xF0 ? 4 : lead >= 0xE0 ? 3 : lead >= 0xC0 ? 2 : 1
            guard length > 1, index + length <= count else {
                flush()
                index += 1
                continue
            }
            var value = UInt32(lead) & (length == 2 ? 0x1F : length == 3 ? 0x0F : 0x07)
            for offset in 1..<length { value = value << 6 | (UInt32(bytes[index + offset]) & 0x3F) }
            if isCJK(scalar: value) {
                if marksAfterRun {
                    joins.append(run.count)
                    marksAfterRun = false
                }
                run.append(index..<index + length)
            } else if !run.isEmpty {
                if isCJKJoinMark(value) { marksAfterRun = true } else { flush() }
            }
            index += length
        }
        flush()
        return out
    }

    // MARK: Index side

    /// What the word/bigram index stores for a text: every overlapping
    /// bigram of each CJK run and every Latin word, one-character words
    /// included (a compound term such as `v2.0` or `3.14` is the phrase
    /// `"v2 0"`), space separated, lower-cased. A one-character query term
    /// stays excluded by query analysis, not here. CJK terms of three or more
    /// characters are found through the trigram index instead.
    static func bigramDocument(_ text: String) -> String {
        var out: [String] = []
        var run: [Character] = []
        var word = ""
        func flushRun() {
            if run.count >= 2 {
                for index in 0..<(run.count - 1) { out.append(String(run[index...index + 1])) }
            }
            run.removeAll(keepingCapacity: true)
        }
        func flushWord() {
            if !word.isEmpty { out.append(word) }
            word = ""
        }
        for character in text.lowercased() {
            if isCJK(character) {
                flushWord()
                run.append(character)
            } else if isWordCharacter(character) {
                flushRun()
                word.append(character)
            } else {
                flushRun()
                flushWord()
            }
        }
        flushRun()
        flushWord()
        return out.joined(separator: " ")
    }

    // MARK: Matching

    /// Whether `term` occurs in `text` (already lower-cased): CJK terms as
    /// substrings; Latin terms only where a word starts, and a two-character
    /// Latin term only as a whole word (so `ci` does not match `decision`).
    static func matches(_ term: MemoryQueryTerm, in text: String) -> Bool {
        matches(term, inUTF8: Array(text.utf8))
    }

    /// The same on the text's UTF-8 bytes: a byte search (`memmem`), since
    /// a lower-cased term occurs in a lower-cased text exactly where its
    /// bytes do. Callers convert a long text once and test every term on it.
    static func matches(_ term: MemoryQueryTerm, inUTF8 text: [UInt8]) -> Bool {
        let needle = Array(term.text.utf8)
        guard !needle.isEmpty, needle.count <= text.count else { return false }
        return text.withUnsafeBytes { haystack -> Bool in
            needle.withUnsafeBytes { pattern -> Bool in
                guard let base = haystack.baseAddress, let patternBase = pattern.baseAddress else { return false }
                var offset = 0
                while offset + needle.count <= text.count {
                    guard let found = memmem(base + offset, text.count - offset, patternBase, needle.count) else { return false }
                    let start = base.distance(to: UnsafeRawPointer(found))
                    if term.isCJK { return true }
                    let end = start + needle.count
                    let startsWord = start == 0 || !isWordCharacter(characterEnding: start, in: text)
                    let endsWord = end == text.count || !isWordCharacter(characterStarting: end, in: text)
                    if startsWord && (needle.count > 2 || endsWord) { return true }
                    offset = start + 1
                }
                return false
            }
        }
    }

    /// The character whose last byte is just before `index`.
    private static func isWordCharacter(characterEnding index: Int, in bytes: [UInt8]) -> Bool {
        let last = bytes[index - 1]
        if last < 0x80 { return isASCIIWordByte(last) }
        var lead = index - 1
        while lead > 0, bytes[lead] & 0xC0 == 0x80 { lead -= 1 }
        return isWordCharacter(String(decoding: bytes[lead..<index], as: UTF8.self).first ?? " ")
    }

    /// The character starting at `index`.
    private static func isWordCharacter(characterStarting index: Int, in bytes: [UInt8]) -> Bool {
        let first = bytes[index]
        if first < 0x80 { return isASCIIWordByte(first) }
        var end = index + 1
        while end < bytes.count, bytes[end] & 0xC0 == 0x80 { end += 1 }
        return isWordCharacter(String(decoding: bytes[index..<end], as: UTF8.self).first ?? " ")
    }

    private static func isASCIIWordByte(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
    }

    /// The matched terms of each concept, adjacent pieces merged back into
    /// the text they came from (墨水 + 水屏 → 墨水屏), in query order.
    static func display(matched: Set<String>, analysis: MemoryQueryAnalysis) -> [String] {
        var out: [String] = []
        var byConcept: [Int: [MemoryQueryTerm]] = [:]
        for term in analysis.terms where matched.contains(term.text) { byConcept[term.concept, default: []].append(term) }
        for concept in byConcept.keys.sorted() {
            let terms = byConcept[concept]!.sorted { $0.position < $1.position }
            if let whole = terms.first(where: \.isThreeHanWhole) {
                out.append(whole.text)
                continue
            }
            if !terms[0].isCJK || !terms[0].isPiece {
                out += terms.map(\.text)
                continue
            }
            var merged = terms[0].text
            var last = terms[0].position
            for term in terms.dropFirst() {
                if term.position == last + 1, let tail = term.text.last {
                    merged.append(tail)
                } else {
                    out.append(merged)
                    merged = term.text
                }
                last = term.position
            }
            out.append(merged)
        }
        return out
    }
}
