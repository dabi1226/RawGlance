import Foundation
import Darwin

extension SSHLibraryStore {
    static func kind(for name: String, directory: Bool) -> MediaKind {
        guard !directory else { return .other }
        let kind = MediaKind(extension: (name as NSString).pathExtension)
        return kind == .image || kind == .raw || kind == .video ? kind : .other
    }

    fileprivate static func isPhoto(_ name: String) -> Bool {
        let kind = kind(for: name, directory: false)
        return kind == .image || kind == .raw
    }

    /// Pages have a fixed little-endian prefix and a UTF-8 leaf name, never a
    /// URL from the peer. Reject a malformed page instead of caching half a list.
    static func appendPage(_ data: Data, in folder: URL, to items: inout [MediaItem],
                           seen: inout Set<Data>, sample: Bool) throws {
        try data.withUnsafeBytes { bytes in
            var position = 0
            while position < bytes.count {
                guard bytes.count - position >= 35, items.count < 500_000 else { throw SSHLibraryError.protocolFailure }
                func read<T: FixedWidthInteger>(_ offset: Int, _: T.Type) -> T {
                    T(littleEndian: bytes.loadUnaligned(fromByteOffset: position + offset, as: T.self))
                }
                let length = Int(read(0, UInt16.self))
                let type = bytes[position + 2]
                let size = read(3, Int64.self)
                let modified = read(11, Int64.self)
                let created = read(19, Int64.self)
                let inode = read(27, UInt64.self)
                position += 35
                guard type <= 1, size >= 0, type == 0 || size == 0,
                      (1...1024).contains(length), length <= bytes.count - position else {
                    throw SSHLibraryError.protocolFailure
                }
                let leaf = Data(bytes[position..<(position + length)])
                position += length
                guard let name = String(data: leaf, encoding: .utf8), !name.contains("/"),
                      SSHLibrary.validRelativePath(name), seen.insert(leaf).inserted else {
                    throw SSHLibraryError.protocolFailure
                }
                let directory = type == 1
                let kind = kind(for: name, directory: directory)
                guard !sample || kind == .image || kind == .raw else { throw SSHLibraryError.protocolFailure }
                let url = folder.appendingPathComponent(name, isDirectory: directory)
                items.append(MediaItem(url: url, name: name, kind: kind, isDirectory: directory, size: size,
                                       modified: Date(timeIntervalSince1970: Double(modified) / 1e9),
                                       created: Date(timeIntervalSince1970: Double(created) / 1e9), fileID: inode))
            }
        }
    }

    func scan(_ directory: URL, limit: Int = 0, sample: Bool = false, needed: () -> Bool = { true },
              onPartial: (([MediaItem]) -> Void)? = nil) throws -> [MediaItem] {
        do {
            return try readListing(directory, limit: limit, sample: sample, needed: needed, onPartial: onPartial)
        } catch SSHLibraryError.changed {
            // A writer changed the directory between pages. Never publish a
            // mixed snapshot or loop on a directory with continuous updates.
            return try readListing(directory, limit: limit, sample: sample, needed: needed, onPartial: nil)
        }
    }

    private func readListing(_ directory: URL, limit: Int, sample: Bool, needed: () -> Bool,
                             onPartial: (([MediaItem]) -> Void)?) throws -> [MediaItem] {
        guard let path = directory.sshRelativePath else { throw SSHLibraryError.removed }
        let folder = directory.browsingDirectoryURL
        return try connection(for: directory).perform(needed: needed) { channel in
            var items = [MediaItem]()
            var seen = Set<Data>()
            var sent = false
            let listing = try channel.list(path, limit: limit, sample: sample, needed: needed) { page in
                guard needed() else { throw CancellationError() }
                try Self.appendPage(page, in: folder, to: &items, seen: &seen, sample: sample)
                guard limit == 0 || items.count <= limit else { throw SSHLibraryError.protocolFailure }
                if !sent, items.count >= 96, needed() {
                    sent = true
                    onPartial?(items)
                }
            }
            guard listing.count == items.count else { throw SSHLibraryError.protocolFailure }
            if limit == 0, let identity = listing.folder, needed() {
                rememberFolder(folder, identity: identity)
            }
            return items
        }
    }

    private static func hasRemotePreview(_ url: URL) -> Bool {
        switch url.pathExtension.lowercased() {
        case "jpg", "jpeg", "jpe", "jfif", "dng", "arw": return true
        default: return false
        }
    }

    public func thumbnail(_ item: MediaItem, edge: Int, preferEmbedded: Bool = false,
                          needed: @escaping () -> Bool) throws -> ThumbnailResult {
        guard let relative = item.url.sshRelativePath, !item.isDirectory, item.kind == .image || item.kind == .raw else {
            throw SSHLibraryError.unavailable
        }
        if Self.hasRemotePreview(item.url) {
            if preferEmbedded, item.kind == .image, item.size > ThumbnailDecoder.networkReadBudget {
                let head = try read(item, range: 0..<ThumbnailDecoder.networkReadBudget, needed: needed)
                if let icon = ThumbnailDecoder.quickEmbedded(in: head, edge: edge, floor: min(96, edge)) { return icon }
            }
            let request = try SSHFileRequest(relative: relative, version: item.version)
            do {
                let packet = try connection(for: item.url).perform(needed: needed) {
                    try $0.preview(request, edge: edge, needed: needed)
                }
                if let result = try ThumbnailDecoder.sshPreview(packet, item: item, edge: edge, needed: needed) {
                    return result
                }
            } catch SSHLibraryError.unavailable {
                // The embedded preview is optional. Never fall back to a mounted path.
            }
        }
        if item.kind == .raw,
           let raw = try RawPreviewExtractor.extract(item, store: self, maxPixelSize: edge, minimumEdge: min(320, edge),
                                                     shouldContinue: needed) {
            return raw
        }
        return try withOriginal(item.url, version: item.version, needed: needed) { local in
            try ThumbnailDecoder.decode(url: local, maxPixelSize: edge, readBudget: ThumbnailDecoder.networkReadBudget,
                                        knownFileSize: item.size, network: true, shouldContinue: needed)
        }
    }

    /// Read just the selected bytes, checking the
    /// listing's version on each server-side open, including after pread.
    func read(_ item: MediaItem, range: Range<Int>, needed: () -> Bool) throws -> Data {
        guard let relative = item.url.sshRelativePath, range.lowerBound >= 0,
              range.upperBound <= item.size, range.count <= 42 * 1024 * 1024 else { throw SSHLibraryError.unavailable }
        let request = try SSHFileRequest(relative: relative, version: item.version)
        return try connection(for: item.url).perform(needed: needed) { channel in
            var data = Data(capacity: range.count)
            try Self.read(request, from: channel, range: range, needed: needed) { data.append($0) }
            return data
        }
    }

    private static func read(_ request: SSHFileRequest, from channel: SSHLibraryChannel,
                             range: Range<Int>, needed: () -> Bool, consume: (Data) throws -> Void) throws {
        var offset = range.lowerBound
        while offset < range.upperBound {
            guard needed() else { throw CancellationError() }
            let length = min(2 * 1024 * 1024, range.upperBound - offset)
            let bytes = try channel.read(request, start: offset, length: length, needed: needed)
            guard bytes.count == length else { throw SSHLibraryError.protocolFailure }
            try consume(bytes)
            offset += length
        }
    }

    /// ImageIO, the isolated decoder and ExifTool can require a seekable file.
    /// They receive a temporary private Mac file, never the remote URL's .path.
    public func withOriginal<T>(_ url: URL, version: MediaVersion, needed: @escaping () -> Bool,
                                use: (URL) throws -> T) throws -> T {
        guard let relative = url.sshRelativePath, !relative.isEmpty,
              Self.isPhoto(url.lastPathComponent) else { throw SSHLibraryError.unavailable }
        guard version.size <= MediaLimits.readByteLimit(network: true, thumbnail: false) else {
            throw SSHLibraryError.originalTooLarge
        }
        let request = try SSHFileRequest(relative: relative, version: version)
        let client = try connection(for: url)
        return try originals.withFile(url, version: version, needed: needed) { output, interested in
            try client.perform(needed: interested) { channel in
                try Self.read(request, from: channel, range: 0..<Int(request.size), needed: interested) {
                    try output.write(contentsOf: $0)
                }
            }
        } use: { local in
            guard needed(), library(for: url) != nil else { throw CancellationError() }
            let value = try use(local)
            guard needed(), library(for: url) != nil else { throw CancellationError() }
            return value
        }
    }
}

/// Share simultaneous preview and EXIF reads of the same version. No original
/// is indexed or retained after the last active consumer returns.
final class SSHOriginalPool {
    private struct Key: Hashable {
        let url: URL
        let version: MediaVersion
    }
    private final class Entry {
        let ready = DispatchGroup()
        let id = UUID().uuidString
        var result: Result<URL, Error>?
        var readers = 0
        init() { ready.enter() }
    }

    private let lock = NSLock()
    private let slots = DispatchSemaphore(value: 3)
    private var active = [Key: Entry]()

    func withFile<T>(_ url: URL, version: MediaVersion, needed: @escaping () -> Bool,
                     download: (FileHandle, () -> Bool) throws -> Void, use: (URL) throws -> T) throws -> T {
        guard needed() else { throw CancellationError() }
        let key = Key(url: url, version: version)
        let (entry, owner) = lock.withLock { () -> (Entry, Bool) in
            let entry = active[key] ?? Entry()
            active[key] = entry
            entry.readers += 1
            return (entry, entry.readers == 1)
        }
        defer {
            let last = lock.withLock { () -> Bool in
                entry.readers -= 1
                guard entry.readers == 0 else { return false }
                active.removeValue(forKey: key)
                return true
            }
            if last { SSHOriginalFiles.shared.remove(entry.id) }
        }
        if owner {
            func interested() -> Bool { needed() || lock.withLock { entry.readers > 1 } }
            entry.result = Result {
                while slots.wait(timeout: .now() + 0.025) == .timedOut {
                    guard interested() else { throw CancellationError() }
                }
                defer { slots.signal() }
                let (local, output) = try SSHOriginalFiles.shared.create(entry.id, name: url.lastPathComponent)
                do {
                    try download(output, interested)
                    try output.close()
                } catch {
                    try? output.close()
                    throw error
                }
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: version.modified)],
                                                      ofItemAtPath: local.path)
                return local
            }
            entry.ready.leave()
        } else {
            while entry.ready.wait(timeout: .now() + 0.025) == .timedOut {
                guard needed() else { throw CancellationError() }
            }
        }
        guard needed(), let result = entry.result else { throw CancellationError() }
        return try use(result.get())
    }
}

/// The app may quit while a background preview still owns a copy. Keep a
/// directory lock until its last reader returns, and unlink our own copies at
/// process exit. After a crash the OS releases the lock, allowing reclamation
/// on the next read. Never recursively remove a directory in the temp area.
final class SSHOriginalFiles: @unchecked Sendable {
    static let shared: SSHOriginalFiles = {
        let owner = Bundle.main.bundleIdentifier ?? "RawGlance"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(owner + ".SSHOriginals", isDirectory: true)
        let files = SSHOriginalFiles(root: root)
        atexit { SSHOriginalFiles.shared.shutdown() }
        return files
    }()

    private struct Lease {
        let handle: FileHandle
        let name: String
    }
    private let root: URL
    private let lock = NSLock()
    private var leases = [String: Lease]()
    private var firstUse = true
    private var closed = false
    private let marker = ".rawglance-original-v1"

    init(root: URL) { self.root = root }

    private func lockedFolder(_ parent: Int32, id: String) throws -> FileHandle {
        let fd = openat(parent, id, O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_RDONLY)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
              flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw POSIXError(.EBUSY) }
        return handle
    }

    func create(_ id: String, name: String) throws -> (URL, FileHandle) {
        try lock.withLock {
            guard !closed else { throw CancellationError() }
            guard UUID(uuidString: id)?.uuidString == id, !name.isEmpty, !name.contains("/"),
                  SSHLibrary.validRelativePath(name) else { throw CocoaError(.fileReadInvalidFileName) }
            if firstUse { firstUse = false; reclaimAbandoned() }
            return try CacheFile.withDirectory(root, create: true) { parent in
                guard mkdirat(parent, id, 0o700) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                let folder = try lockedFolder(parent, id: id)
                let fd = folder.fileDescriptor
                let flags = O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC
                let tag = openat(fd, marker, flags, 0o600)
                guard tag >= 0 else {
                    let failure = POSIXError(.init(rawValue: errno) ?? .EIO)
                    unlinkat(parent, id, AT_REMOVEDIR)
                    throw failure
                }
                close(tag)
                let file = openat(fd, name, flags, 0o600)
                guard file >= 0 else {
                    let failure = POSIXError(.init(rawValue: errno) ?? .EIO)
                    unlinkat(fd, marker, 0)
                    unlinkat(parent, id, AT_REMOVEDIR)
                    throw failure
                }
                leases[id] = Lease(handle: folder, name: name)
                let local = root.appendingPathComponent(id, isDirectory: true).appendingPathComponent(name, isDirectory: false)
                return (local, FileHandle(fileDescriptor: file, closeOnDealloc: true))
            }
        }
    }

    private func reclaimAbandoned() {
        guard let candidates = try? CacheFile.names(in: root) else { return }
        for id in candidates where UUID(uuidString: id)?.uuidString == id {
            try? CacheFile.withDirectory(root) { parent in
                let handle = try lockedFolder(parent, id: id)
                defer { try? handle.close() }
                let names = try CacheFile.names(in: root, folders: [id])
                var tag = stat()
                guard names.contains(marker), names.count <= 2,
                      fstatat(handle.fileDescriptor, marker, &tag, AT_SYMLINK_NOFOLLOW) == 0,
                      tag.st_mode & S_IFMT == S_IFREG, tag.st_size == 0, tag.st_uid == geteuid() else { return }
                let file = names.first { $0 != marker }
                if let file {
                    var info = stat()
                    guard !file.hasPrefix("."), SSHLibraryStore.isPhoto(file),
                          fstatat(handle.fileDescriptor, file, &info, AT_SYMLINK_NOFOLLOW) == 0,
                          info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
                          info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { return }
                    unlinkat(handle.fileDescriptor, file, 0)
                }
                unlinkat(handle.fileDescriptor, marker, 0)
                unlinkat(parent, id, AT_REMOVEDIR)
            }
        }
    }

    private func release(_ id: String) {
        guard let lease = leases.removeValue(forKey: id) else { return }
        defer { try? lease.handle.close() }
        let fd = lease.handle.fileDescriptor
        guard unlinkat(fd, lease.name, 0) == 0 || errno == ENOENT else { return }
        unlinkat(fd, marker, 0)
        _ = try? CacheFile.withDirectory(root) { unlinkat($0, id, AT_REMOVEDIR) }
    }

    func remove(_ id: String) { lock.withLock { release(id) } }

    func shutdown() {
        lock.withLock {
            closed = true
            for id in Array(leases.keys) { release(id) }
        }
    }
}
