import Darwin
import Foundation

/// Why a conversion did not produce a session.
public enum SessionConversionError: Error, Equatable, Sendable {
    /// Only Claude Code ⇄ Codex sessions convert.
    case unsupportedSource
    /// The source log is not where its provider keeps sessions, is a
    /// symlink, or no longer holds the session the row named.
    case sourceNotVerified
    case sourceUnreadable
    /// The session recorded no working directory, so there is nowhere the
    /// target CLI could resume it from.
    case noWorkingDirectory
    /// Claude Code hashes very long project paths in a way that cannot be
    /// reproduced here.
    case workingDirectoryUnsupported
    /// No user message survived — nothing to resume.
    case nothingToConvert
    /// The target harness's session directory does not exist (it has never
    /// been run on this Mac) or is not a plain directory.
    case targetDirectoryMissing(String)
    /// A path on the way to the new file escapes the target root or is a
    /// symlink.
    case targetPathRejected
    /// The new file's name is already taken. Never overwritten.
    case targetExists
    case writeFailed(String)
    /// The written file did not read back as the session it was meant to be.
    case verificationFailed

    public var message: String {
        switch self {
        case .unsupportedSource: "Only Claude Code and Codex sessions can be converted."
        case .sourceNotVerified: "The session's log could not be verified; refresh the list and try again."
        case .sourceUnreadable: "The session's log could not be read."
        case .noWorkingDirectory: "The session recorded no working directory to resume it in."
        case .workingDirectoryUnsupported: "Claude Code cannot resume sessions for a folder path this long."
        case .nothingToConvert: "The session has no user message to carry over."
        case let .targetDirectoryMissing(path): "\(path) does not exist; run the target CLI once first."
        case .targetPathRejected: "The target session folder is not a plain folder inside the harness's own directory."
        case .targetExists: "A session file with the new name already exists; nothing was written."
        case let .writeFailed(reason): "The new session could not be written: \(reason)"
        case .verificationFailed: "The new session did not read back correctly and was removed."
        }
    }
}

extension SessionConversionError: LocalizedError {
    public var errorDescription: String? { message }
}

public struct SessionConversionResult: Sendable {
    public let target: SessionConversionTarget
    /// The new session as the target adapter reads it back.
    public let summary: SessionSummary
    public let stats: SessionConversionStats
}

/// Converts a Claude Code session into a new Codex session and the reverse.
///
/// This is the one place Vibe Bar *creates* a file in an agent's own session
/// directory (`AGENTS.md` § 7), so it is fenced the way `SessionDeleter` is:
///
/// 1. the source is re-verified before it is read — canonicalized and
///    strictly below its adapter's roots, not a symlink, and re-parsed to the
///    session id the row named; it is only ever read;
/// 2. the target lives strictly below the target harness's own root
///    (`~/.claude/projects`, `~/.codex/sessions`), which must already exist;
///    every directory created or walked on the way is a real directory, never
///    a symlink;
/// 3. the session id is new, and the file is written to a temporary sibling
///    and moved into place with `RENAME_EXCL` — an existing file is never
///    replaced or modified;
/// 4. the new file must read back through the kit adapter as the new id, or
///    it is removed again.
public struct SessionConverter: Sendable {
    private let homeDirectory: String
    private let registry: SessionProviderRegistry

    public init(homeDirectory: String = RealHomeDirectory.path, registry: SessionProviderRegistry? = nil) {
        self.homeDirectory = homeDirectory
        self.registry = registry ?? SessionProviderRegistry.standard(homeDirectory: homeDirectory)
    }

    /// Whether a list row may offer conversion at all.
    public static func canConvert(_ summary: SessionSummary) -> Bool {
        guard SessionConversionTarget.target(for: summary.provider) != nil else { return false }
        if summary.provider == .codex,
           CodexSessionAdapter.autoReviewParentSessionID(providerVariant: summary.providerVariant) != nil {
            return false
        }
        if summary.provider == .claude,
           URL(fileURLWithPath: summary.sourcePath).lastPathComponent.hasPrefix("agent-") {
            return false
        }
        return true
    }

    public func convert(_ summary: SessionSummary, now: Date = Date()) throws -> SessionConversionResult {
        guard Self.canConvert(summary),
              let target = SessionConversionTarget.target(for: summary.provider),
              let sourceAdapter = registry.adapter(for: summary.provider),
              let targetAdapter = registry.adapter(for: target.provider)
        else { throw SessionConversionError.unsupportedSource }

        let sourceURL = try verifiedSource(summary, adapter: sourceAdapter)
        var transcript = ConversationTranscript()
        let isClaude = summary.provider == .claude
        guard JSONLLineScanner.forEachLine(in: sourceURL, { line in
            if isClaude {
                ClaudeConversationReader.add(line, to: &transcript)
            } else {
                CodexConversionReader.add(line, to: &transcript)
            }
        }) else {
            throw SessionConversionError.sourceUnreadable
        }
        if transcript.cwd == nil { transcript.cwd = summary.projectDir }
        guard let cwd = transcript.cwd, cwd.hasPrefix("/") else { throw SessionConversionError.noWorkingDirectory }
        guard transcript.hasUserContent else { throw SessionConversionError.nothingToConvert }

        var stats = SessionConversionStats(omitted: transcript.omitted)
        let sessionID: String
        let data: Data
        let root: String
        let components: [String]
        let fileName: String
        switch target {
        case .codex:
            sessionID = ConversionIDs.uuidV7(now: now)
            data = try CodexRolloutWriter.render(
                transcript, sessionID: sessionID, cwd: cwd,
                modelProvider: codexModelProvider(), now: now, stats: &stats
            )
            root = ".codex/sessions"
            let parts = Self.localDateParts(now)
            components = [parts.year, parts.month, parts.day]
            fileName = "rollout-\(parts.year)-\(parts.month)-\(parts.day)T\(parts.time)-\(sessionID).jsonl"
        case .claudeCode:
            guard let folder = ClaudeTranscriptWriter.projectFolderName(for: cwd) else {
                throw SessionConversionError.workingDirectoryUnsupported
            }
            sessionID = UUID().uuidString.lowercased()
            data = try ClaudeTranscriptWriter.render(transcript, sessionID: sessionID, cwd: cwd, now: now, stats: &stats)
            root = ".claude/projects"
            components = [folder]
            fileName = sessionID + ".jsonl"
        }

        let written = try SessionConversionFileWriter.writeNew(
            data,
            home: URL(fileURLWithPath: homeDirectory),
            rootComponents: root.split(separator: "/").map(String.init),
            components: components,
            fileName: fileName
        )
        guard let readBack = try? targetAdapter.extractMetadata(fileURL: written),
              readBack.sessionID == sessionID
        else {
            unlink(written.path)
            throw SessionConversionError.verificationFailed
        }
        return SessionConversionResult(target: target, summary: readBack, stats: stats)
    }

    /// The same containment, symlink and re-parsed-id terms the deleter
    /// applies, before a single byte of the source is read.
    private func verifiedSource(_ summary: SessionSummary, adapter: any SessionProviderAdapter) throws -> URL {
        let roots = adapter.roots(homeDirectory: homeDirectory)
            .map { $0.resolvingSymlinksInPath().standardizedFileURL.path }
        let path = summary.sourcePath
        guard SessionPathFence.isContained(path, in: roots),
              !SessionPathFence.isSymbolicLink(path)
        else { throw SessionConversionError.sourceNotVerified }
        let url = URL(fileURLWithPath: path)
        guard let reparsed = try? adapter.extractMetadata(fileURL: url),
              reparsed.sessionID == summary.sessionID
        else { throw SessionConversionError.sourceNotVerified }
        guard let transcript = adapter.transcriptFileURL(for: reparsed),
              SessionPathFence.isContained(transcript.path, in: roots),
              !SessionPathFence.isSymbolicLink(transcript.path)
        else { throw SessionConversionError.sourceNotVerified }
        return transcript
    }

    /// A resumed Codex thread must carry the provider Codex runs on now, or
    /// it refuses to continue it. The top-level `model_provider` key of
    /// `config.toml`, else Codex's default.
    func codexModelProvider() -> String {
        let url = URL(fileURLWithPath: homeDirectory).appendingPathComponent(".codex/config.toml")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return "openai" }
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { break }
            guard line.hasPrefix("model_provider"),
                  let equals = line.firstIndex(of: "=")
            else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces)
            guard key == "model_provider" else { continue }
            var value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if let hash = value.firstIndex(of: "#"), !value.hasPrefix("\"") { value = String(value[..<hash]) }
            value = value.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
            if let quote = value.firstIndex(where: { $0 == "\"" || $0 == "'" }) { value = String(value[..<quote]) }
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
            if !value.isEmpty, value.unicodeScalars.allSatisfy(allowed.contains) { return value }
        }
        return "openai"
    }

    static func localDateParts(_ date: Date) -> (year: String, month: String, day: String, time: String) {
        let calendar = Calendar(identifier: .gregorian)
        let parts = calendar.dateComponents(in: TimeZone.current, from: date)
        func pad(_ value: Int?, _ width: Int = 2) -> String {
            let string = String(value ?? 0)
            return String(repeating: "0", count: max(0, width - string.count)) + string
        }
        return (pad(parts.year, 4), pad(parts.month), pad(parts.day),
                "\(pad(parts.hour))-\(pad(parts.minute))-\(pad(parts.second))")
    }
}

/// Creates one new file under an agent's root and nothing else.
enum SessionConversionFileWriter {
    /// `rootComponents` lead from `home` to the harness's session root
    /// (`.claude`, `projects`). Each of them — the root included — must
    /// already exist as a real directory: one that is a symlink is refused
    /// before anything is resolved, so a linked root can never move the
    /// write outside the harness's own tree. Only `home` itself is resolved.
    static func writeNew(
        _ data: Data, home: URL, rootComponents: [String], components: [String], fileName: String
    ) throws -> URL {
        guard !rootComponents.isEmpty,
              (rootComponents + components + [fileName]).allSatisfy(isPlainComponent)
        else { throw SessionConversionError.targetPathRejected }
        var rootPath = home.resolvingSymlinksInPath().standardizedFileURL.path
        for component in rootComponents {
            rootPath += "/" + component
            var info = stat()
            guard lstat(rootPath, &info) == 0 else {
                throw SessionConversionError.targetDirectoryMissing(rootComponents.joined(separator: "/"))
            }
            switch info.st_mode & S_IFMT {
            case S_IFDIR: continue
            case S_IFLNK: throw SessionConversionError.targetPathRejected
            default: throw SessionConversionError.targetDirectoryMissing(rootComponents.joined(separator: "/"))
            }
        }
        let canonicalRoot = rootPath

        // Walk from the canonical root, creating what is missing and
        // refusing anything on the way that is not a real directory.
        var directory = canonicalRoot
        for component in components {
            directory += "/" + component
            var info = stat()
            if lstat(directory, &info) == 0 {
                guard (info.st_mode & S_IFMT) == S_IFDIR else { throw SessionConversionError.targetPathRejected }
                continue
            }
            if mkdir(directory, 0o700) != 0 {
                guard errno == EEXIST, lstat(directory, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
                    throw SessionConversionError.writeFailed(String(cString: strerror(errno)))
                }
            }
        }
        let finalPath = directory + "/" + fileName
        guard SessionPathFence.isContained(finalPath, in: [canonicalRoot]) else { throw SessionConversionError.targetPathRejected }

        var probe = stat()
        if lstat(finalPath, &probe) == 0 { throw SessionConversionError.targetExists }

        let tempPath = directory + "/.vibebar-convert-" + UUID().uuidString.lowercased() + ".tmp"
        let fd = open(tempPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SessionConversionError.writeFailed(String(cString: strerror(errno))) }
        var failure: String?
        data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let wrote = write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if wrote < 0 {
                    if errno == EINTR { continue }
                    failure = String(cString: strerror(errno))
                    return
                }
                offset += wrote
            }
        }
        if failure == nil, fsync(fd) != 0 { failure = String(cString: strerror(errno)) }
        close(fd)
        if let failure {
            unlink(tempPath)
            throw SessionConversionError.writeFailed(failure)
        }
        // RENAME_EXCL: the move fails rather than replace a file that
        // appeared since the probe above.
        if renamex_np(tempPath, finalPath, UInt32(RENAME_EXCL)) != 0 {
            let code = errno
            unlink(tempPath)
            if code == EEXIST { throw SessionConversionError.targetExists }
            throw SessionConversionError.writeFailed(String(cString: strerror(code)))
        }
        return URL(fileURLWithPath: finalPath)
    }

    private static func isPlainComponent(_ component: String) -> Bool {
        !component.isEmpty && component != "." && component != ".."
            && !component.contains("/") && !component.contains("\0")
    }

}

/// The containment and symlink checks `SessionDeleter` applies, shared by
/// the trasher and the converter.
enum SessionPathFence {
    /// Strictly below one of `roots` after symlink resolution. The root
    /// itself never qualifies.
    static func isContained(_ path: String, in roots: [String]) -> Bool {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        return roots.contains { resolved.hasPrefix($0 + "/") }
    }

    static func isSymbolicLink(_ path: String) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFLNK
    }
}
