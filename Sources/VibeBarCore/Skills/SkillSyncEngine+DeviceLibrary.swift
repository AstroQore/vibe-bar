import CryptoKit
import Darwin
import Foundation

extension SkillSyncEngine {
    struct LibraryTree {
        var metadata: [String: String] = [:]
        var entries: [SyncLibraryArchive.Entry] = []
        var ignoredPaths: [String] = []
        var modifiedAt: Date?
        var count = 0
        var bytes = 0
        var stamp: Data {
            var digest = SHA256()
            for path in metadata.keys.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
                digest.update(data: Data(metadata[path, default: ""].utf8))
            }
            return Data(digest.finalize())
        }

        mutating func read(_ root: Int32, path: String = "", payload: Bool) throws {
            if path.isEmpty {
                var info = stat()
                guard fstat(root, &info) == 0 else { throw DeviceSyncLibraryError.changed }
                recordMetadata(path: "", info: info)
            }
            let fd = openat(root, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard fd >= 0 else { throw DeviceSyncLibraryError.unavailable }
            guard let directory = fdopendir(fd) else {
                close(fd)
                throw DeviceSyncLibraryError.unavailable
            }
            defer { closedir(directory) }
            while true {
                errno = 0
                guard let item = readdir(directory) else {
                    guard errno == 0 else { throw DeviceSyncLibraryError.unavailable }
                    return
                }
                try Task.checkCancellation()
                let length = Int(item.pointee.d_namlen)
                let name = withUnsafeBytes(of: &item.pointee.d_name) {
                    String(bytes: $0.prefix(length), encoding: .utf8)
                }
                guard let name else { throw DeviceSyncLibraryError.invalidContent }
                if name == "." || name == ".." { continue }
                let relative = path.isEmpty ? name : path + "/" + name
                if SyncLibraryArchive.ignores(name) {
                    ignoredPaths.append(relative)
                    continue
                }
                try SyncLibraryArchive.validatePath(relative)
                count += 1
                guard count <= SyncLibraryArchive.maximumEntries else { throw DeviceSyncLibraryError.tooLarge }
                var info = stat()
                guard fstatat(root, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw DeviceSyncLibraryError.changed }
                let kind = info.st_mode & S_IFMT
                if kind == S_IFLNK { throw DeviceSyncLibraryNotice.symbolicLink(path: relative) }
                guard kind == S_IFREG || kind == S_IFDIR else { throw DeviceSyncLibraryError.invalidContent }
                let size = kind == S_IFDIR ? 0 : info.st_size
                guard size >= 0, size <= SyncLibraryArchive.limit - bytes else { throw DeviceSyncLibraryError.tooLarge }
                bytes += Int(size)
                recordMetadata(path: relative, info: info)
                if kind == S_IFREG {
                    let date = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec))
                    if modifiedAt.map({ $0 < date }) ?? true { modifiedAt = date }
                    if !payload { continue }
                }
                let flags = O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW | (kind == S_IFDIR ? O_DIRECTORY : 0)
                let child = openat(root, name, flags)
                guard child >= 0 else { throw DeviceSyncLibraryError.changed }
                defer { close(child) }
                var opened = stat()
                guard fstat(child, &opened) == 0, opened.st_ino == info.st_ino,
                      opened.st_dev == info.st_dev, opened.st_mode == info.st_mode else {
                    throw DeviceSyncLibraryError.changed
                }
                if kind == S_IFDIR {
                    let childrenBefore = entries.count
                    let ignoredBefore = ignoredPaths.count
                    try read(child, path: relative, payload: payload)
                    // A directory kept solely to house local-only paths
                    // must not reappear in the shared archive after install.
                    if payload, entries.count != childrenBefore || ignoredPaths.count == ignoredBefore {
                        entries.append(.init(relative, nil))
                    }
                } else {
                    let handle = FileHandle(fileDescriptor: child, closeOnDealloc: false)
                    let contents = try handle.read(upToCount: Int(size) + 1) ?? Data()
                    guard contents.count == size, fstat(child, &opened) == 0,
                          opened.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec,
                          opened.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec else {
                        throw DeviceSyncLibraryError.changed
                    }
                    entries.append(.init(relative, contents, executable: info.st_mode & 0o111 != 0))
                }
            }
        }
        private mutating func recordMetadata(path: String, info: stat) {
            let fields = SkillDirectoryHasher.tidyMetadataFields(path: path, statInfo: info)
            metadata[path] = "\(fields.record)\0\(fields.stamp)\0"
        }
    }

    func libraryArchive(_ name: String, cached: (stamp: Data, data: Data)? = nil) throws -> (stamp: Data, data: Data, modifiedAt: Date?)? {
        try SyncLibraryArchive.validateName(name)
        let shared = sourceDirectory(for: name).deletingLastPathComponent()
        try SkillFileSystem.validateExistingDirectoryAncestors(shared, homeDirectory: homeDirectory)
        let parent = open(shared.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if parent < 0, errno == ENOENT { return nil }
        guard parent >= 0 else { throw DeviceSyncLibraryError.unavailable }
        defer { close(parent) }
        var entry = stat()
        if fstatat(parent, name, &entry, AT_SYMLINK_NOFOLLOW) == 0, entry.st_mode & S_IFMT == S_IFLNK {
            throw DeviceSyncLibraryNotice.linkedSource
        }
        let descriptor = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if descriptor < 0, errno == ENOENT { return nil }
        guard descriptor >= 0 else { throw DeviceSyncLibraryError.invalidContent }
        defer { close(descriptor) }
        var statInfo = stat()
        guard fstat(descriptor, &statInfo) == 0, statInfo.st_uid == geteuid(), statInfo.st_mode & S_IWUSR != 0 else {
            throw DeviceSyncLibraryError.unavailable
        }
        var metadata = LibraryTree()
        try metadata.read(descriptor, payload: false)
        let stamp = metadata.stamp
        if let cached, cached.stamp == stamp { return (stamp, cached.data, metadata.modifiedAt) }
        var content = LibraryTree()
        try content.read(descriptor, payload: true)
        guard stamp == content.stamp else { throw DeviceSyncLibraryError.changed }
        return (stamp, try SyncLibraryArchive.encode(content.entries), content.modifiedAt)
    }

    func libraryArchive(at directory: URL) throws -> Data {
        try SkillFileSystem.validateDirectoryAncestors(directory, homeDirectory: homeDirectory)
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw DeviceSyncLibraryError.unavailable }
        defer { close(fd) }
        var tree = LibraryTree()
        try tree.read(fd, payload: true)
        return try SyncLibraryArchive.encode(tree.entries)
    }

    private func libraryStage(_ operation: UUID) -> URL {
        VibeBarLocalStore.baseDirectory(homeDirectory: homeDirectory).appendingPathComponent("sync", isDirectory: true)
            .appendingPathComponent("library-stage-" + operation.uuidString, isDirectory: true)
    }

    func clearLibraryStage(_ operation: UUID) throws {
        let staging = libraryStage(operation)
        try SkillFileSystem.validateExistingDirectoryAncestors(staging, homeDirectory: homeDirectory)
        switch SkillFileSystem.presence(of: staging) {
        case .absent: return
        case .present(.directory): try FileManager.default.removeItem(at: staging)
        default: throw DeviceSyncLibraryError.changed
        }
    }

    func writeLibraryArchive(_ entries: [SyncLibraryArchive.Entry], at destination: URL,
                             replacing: Bool, expected: Data?, operation: UUID) throws {
        let home = URL(fileURLWithPath: homeDirectory, isDirectory: true)
        let staging = libraryStage(operation)
        try SkillFileSystem.ensureDirectory(staging.deletingLastPathComponent(), stopAt: home, permissions: 0o700)
        let manager = FileManager.default
        try manager.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: staging) }
        for entry in entries where !SyncLibraryArchive.ignoresPath(entry.path) {
            try Task.checkCancellation()
            let target = staging.appendingPathComponent(entry.path)
            if let data = entry.contents {
                try data.write(to: target, options: .withoutOverwriting)
                // Owner execute only. Special bits and write permissions from
                // the publishing device never reach the filesystem.
                try manager.setAttributes([.posixPermissions: entry.executable ? 0o700 : 0o600], ofItemAtPath: target.path)
            } else {
                try manager.createDirectory(at: target, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
            }
        }
        let parent = destination.deletingLastPathComponent()
        try SkillFileSystem.ensureDirectory(parent, stopAt: home)
        guard SkillAppCatalog.isWriteAllowed(destination, homeDirectory: homeDirectory),
              SkillFileSystem.kind(of: destination) == (replacing ? .directory : .missing) else {
            throw DeviceSyncLibraryError.changed
        }
        if replacing {
            try SkillFileSystem.validateDirectoryAncestors(destination, homeDirectory: homeDirectory)
            let fd = open(destination.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw DeviceSyncLibraryError.changed }
            defer { close(fd) }
            var tree = LibraryTree()
            try tree.read(fd, payload: true)
            guard try SyncLibraryArchive.encode(tree.entries) == expected else { throw DeviceSyncLibraryError.changed }
            for path in tree.ignoredPaths.sorted() {
                try Task.checkCancellation()
                let target = staging.appendingPathComponent(path)
                try SkillFileSystem.ensureDirectory(target.deletingLastPathComponent(), stopAt: staging, permissions: 0o700)
                // Copy onto the staging tree before the atomic swap. A failure
                // or cancellation leaves the receiver's original tree intact.
                let source = destination.appendingPathComponent(path)
                try manager.copyItem(at: source, to: target)
            }
            var check = LibraryTree()
            try check.read(fd, payload: false)
            var opened = stat()
            var path = stat()
            guard fstat(fd, &opened) == 0, lstat(destination.path, &path) == 0,
                  opened.st_dev == path.st_dev, opened.st_ino == path.st_ino,
                  check.stamp == tree.stamp, Set(check.ignoredPaths) == Set(tree.ignoredPaths) else {
                throw DeviceSyncLibraryError.changed
            }
        }
        let flags = replacing ? RENAME_SWAP : RENAME_EXCL
        guard renameatx_np(AT_FDCWD, staging.path, AT_FDCWD, destination.path, UInt32(flags)) == 0 else {
            throw DeviceSyncLibraryError.unavailable
        }
    }
}
