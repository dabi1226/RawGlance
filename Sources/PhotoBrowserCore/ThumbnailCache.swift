import Foundation
import ImageIO
import SQLite3
import UniformTypeIdentifiers

/// Thumbnails that outlive the process.
///
/// Every thumbnail this app draws used to be decoded again on the next launch: the pipelines keep
/// `NSCache`s, so quitting threw away all of it. On the folder that started this — 1304 JPEGs and
/// 1304 raw files, 50 GB over SMB — a full pass cost minutes of decoding and tens of gigabytes of
/// reads, every single time the app was opened. The pixels are the same every time; they belong on
/// disk.
///
/// The design's contract, which this follows:
///
/// - One SQLite table (`cached_images`) registers what exists; the pictures themselves are JPEGs
///   sharded under `thumbs/`.
/// - The key is a hash of the source's *identity as it was just enumerated* — path, size,
///   modification time, the requested pixel size and the renderer version. Nothing here can list a
///   directory, and nothing here may be used to decide what a directory contains: a hit only ever
///   answers "this exact file, at this exact version, was already decoded at this exact size".
/// - Lookups are indexed point queries. Reads, decodes and encodes happen outside the transaction.
/// - Every entry carries `last_used` and a byte count so it can be reclaimed without walking the
///   source volume.
///
/// Nothing in here is allowed to fail a photo. A cache that cannot read its database, cannot write
/// its file, or cannot reach the disk reports "no hit" and the caller decodes as before.
public final class ThumbnailCache {

    /// Bumped when the pixels produced by the decode pipeline change in a way that must not be
    /// reused — orientation handling, colour handling, the encoder's settings.
    ///
    /// 2: raw previews are now rotated to the container's own orientation. Version 1 stored them as
    /// found, so portrait DNGs were cached sideways and would keep coming back sideways.
    public static let rendererVersion = 4
    private static let jpegExtensions: Set<String> = ["jpg", "jpeg", "jpe", "jfif"]

    /// Every thumbnail pipeline in the app shares one cache: the same photo is looked at from the
    /// wall, the grid and the filmstrip, and decoding it once for all three is the point.
    public static let shared = ThumbnailCache()

    /// Where a cached picture came from is not interesting to the pipeline; only the pixels are.
    public struct Hit {
        public let image: CGImage
        public let pixelSize: Int
        /// True when the cached picture came from the file's own embedded preview rather than from
        /// decoding the source, so the pipeline knows an upgrade is still owed.
        public let isQuick: Bool
        public let sourceDimensions: (width: Int, height: Int)?
    }

    /// One generated picture, ready to be written.
    public struct Entry {
        public let url: URL
        public let pixelSize: Int
        public let image: CGImage
        /// Where the pixels came from. A quick pass is kept as well, because that is what the app
        /// shows first on every launch and fetching it is not free; the flag is what stops the next
        /// launch from treating it as the finished decode.
        public let source: ThumbnailSource
        /// What the file looked like when the picture was made.
        public let fileSize: Int64
        public let modified: TimeInterval
        public let sourceDimensions: (width: Int, height: Int)?
        /// Which of the two sizes this is. Registered so the table can say what a row is for, and
        /// so reclamation can prefer dropping the expensive large one first.
        public let purpose: ThumbnailTier

        public init(url: URL, pixelSize: Int, image: CGImage, source: ThumbnailSource = .full,
                    fileSize: Int64, modified: TimeInterval, sourceDimensions: (width: Int, height: Int)? = nil,
                    purpose: ThumbnailTier? = nil) {
            self.url = url
            self.pixelSize = pixelSize
            self.image = image
            self.source = source
            self.fileSize = fileSize
            self.modified = modified
            self.sourceDimensions = sourceDimensions
            // The size decides the purpose; callers that already know it can say so.
            self.purpose = purpose ?? (pixelSize > ThumbnailTier.small.pixels ? .large : .small)
        }
    }

    /// Everything the cache needs to know about a request, all of it derivable from a live
    /// enumeration result.
    public struct Key: Hashable {
        public let path: String
        public let fileSize: Int64
        public let modified: TimeInterval
        public let pixelSize: Int

        public init(url: URL, pixelSize: Int) {
            self.init(url: url, pixelSize: pixelSize, stamp: ThumbnailCache.stamp(of: url))
        }

        public init(url: URL, pixelSize: Int, stamp: (size: Int64, modified: TimeInterval)) {
            self.path = url.standardizedFileURL.path
            self.fileSize = stamp.size
            self.modified = stamp.modified
            self.pixelSize = pixelSize
        }
    }

    /// What the file looks like on disk *right now*.
    ///
    /// Deliberately `FileManager`, not `URL.resourceValues`: a `URL` caches the values it has
    /// already fetched, and hands the stale ones back after the file has been rewritten. Measured
    /// on a file rewritten from 97924 to 26232 bytes, the same `URL` kept reporting 97924 while
    /// `stat` reported the new size — which would have made an edited photo keep its old thumbnail,
    /// because the key never changed.
    public static func stamp(of url: URL) -> (size: Int64, modified: TimeInterval) {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return (-1, -1)
        }
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? -1
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? -1
        return (size, modified)
    }

    /// `SQLITE_TRANSIENT`, which Swift cannot import from the C header because it is a macro.
    static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private let root: URL
    /// 上限可以在设置页里改，所以不是常量。读写都在 `stateLock` 下，它和 `allocated` 是一对。
    private var byteLimit: Int64
    /// The registration table's channel. Serial on purpose: SQLite statements are prepared and
    /// stepped here and never from two threads at once.
    private let queue = DispatchQueue(label: "PhotoBrowser.thumbnailCache", qos: .utility)
    /// The pictures' channel. Reading a cached thumbnail means opening a file and decoding a JPEG,
    /// which is exactly the part that should overlap: a screenful is thirty of them, and doing
    /// those one after another put a visible wait in front of every scroll.
    private let writer = DispatchQueue(label: "PhotoBrowser.thumbnailEncoding", qos: .utility)
    private let reads = DispatchQueue(label: "PhotoBrowser.thumbnailCache.reads",
                                      qos: .utility, attributes: .concurrent)
    /// Guards the counters and the in-memory byte total. `queue` alone is not enough once reads
    /// happen off it.
    private let stateLock = NSLock()
    private var database: OpaquePointer?
    /// Bytes the table says are allocated. Kept in memory so a write and a reclaim do not have to
    /// re-sum the whole table.
    private var allocated: Int64 = 0
    private let lock = NSLock()

    public static let limitDefaultsKey = "ThumbnailCacheLimitGiB"
    /// 默认本地磁盘缓存上限 2 GiB（约 1 万张压缩 JPEG 缩略图），兼顾 256/512 GB 机型空间与重复浏览速度；0 表示仅内存模式（不落盘）。
    public static let defaultLimitGiB = 2

    public static var storedLimitGiB: Int {
        guard let object = UserDefaults.standard.object(forKey: limitDefaultsKey) as? NSNumber else {
            return defaultLimitGiB
        }
        return max(0, object.intValue)
    }

    public static var isDiskPersistenceEnabled: Bool {
        storedLimitGiB > 0
    }

    /// 上限优先取设置页存下的偏好（`UserDefaults`），0 表示仅内存不落盘，未设置过则默认 2 GiB。
    public static var preferredByteLimit: Int64 {
        Int64(storedLimitGiB) * 1024 * 1024 * 1024
    }

    public init(root: URL? = nil, byteLimit: Int64? = nil) {
        let fallback = Int64(Self.defaultLimitGiB) * 1024 * 1024 * 1024
        let resolvedLimit = byteLimit ?? (root == nil ? ThumbnailCache.preferredByteLimit : fallback)
        self.root = root ?? ThumbnailCache.defaultRoot()
        self.byteLimit = max(0, resolvedLimit)
        queue.async { [weak self] in self?.open() }
    }

    deinit {
        // All queued operations retain the cache while touching SQLite. The last owner closes
        // the connection before a temporary cache directory can be removed.
        if let database { sqlite3_close_v2(database) }
    }

    /// `~/Library/Caches/<bundle id>/Thumbnails`. Cache data belongs in Caches: the system may
    /// reclaim it, and a re-decode is the only cost.
    public static func defaultRoot() -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let bundle = Bundle.main.bundleIdentifier ?? "io.github.dabi1226.RawGlance"
        return base.appendingPathComponent(bundle, isDirectory: true)
            .appendingPathComponent("Thumbnails", isDirectory: true)
    }

    var databasePath: String { root.appendingPathComponent("thumbnails.sqlite").path }
    var thumbsRoot: URL { root.appendingPathComponent("thumbs", isDirectory: true) }

    // MARK: - Lookup

    /// Synchronous on purpose: the pipeline calls this from its own worker, never from the main
    /// thread, and a miss has to be known before a decode starts.
    public func image(for key: Key) -> Hit? {
        stateLock.lock()
        let disabled = byteLimit <= 0
        stateLock.unlock()
        if disabled { return nil }
        guard let registration = registration(for: key) else { return nil }
        // Decoded off the table's queue, so several tiles can be read at once while the table stays
        // free for the next lookup.
        var result: Hit?
        reads.sync {
            let file = thumbsRoot.appendingPathComponent(registration.relativePath)
            // Older builds could cache the transparent tail of a partial JPEG decode as PNG.
            // Confirm the source for these entries so transparent files keep their own cache.
            if file.pathExtension == "png" {
                let original = URL(fileURLWithPath: key.path, isDirectory: false)
                if Self.jpegExtensions.contains(original.pathExtension.lowercased()) {
                    guard let header = ThumbnailDecoder.readHead(url: original, limit: 3),
                          header.count == 3, !ThumbnailDecoder.isJPEG(header) else { return }
                }
            }
            guard let data = try? Data(contentsOf: file, options: [.mappedIfSafe]),
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, [
                      kCGImageSourceShouldCacheImmediately: true
                  ] as CFDictionary),
                  image.width == registration.width, image.height == registration.height else {
                // The registration outlived its picture: drop it rather than hand back nothing
                // forever.
                drop(key: registration.key, relativePath: registration.relativePath, bytes: nil)
                return
            }
            touch(key: registration.key)
            result = Hit(image: image, pixelSize: max(registration.width, registration.height),
                         isQuick: registration.isQuick, sourceDimensions: registration.sourceDimensions)
        }
        return result
    }

    private struct Registration {
        let key: String
        let relativePath: String
        let width: Int
        let height: Int
        let isQuick: Bool
        let sourceDimensions: (width: Int, height: Int)?
    }

    /// The table row for a key, with no file IO.
    private func registration(for key: Key) -> Registration? {
        var found: Registration?
        queue.sync {
            let columns = "SELECT cache_path, pixel_width, pixel_height, origin, source_width, source_height, file_key FROM cached_images "
            let exact = query(columns + "WHERE file_key = ? LIMIT 1", bind: [hash(of: key)])
            let larger = exact == nil ? query(columns + "WHERE source_path_hash = ? AND source_version = ? "
                + "AND renderer_version = ? AND origin != 'embedded' AND MAX(pixel_width, pixel_height) >= ? "
                + "ORDER BY pixel_width * pixel_height ASC LIMIT 1",
                bind: [hash(of: key.path), "\(key.fileSize)|\(String(key.modified.bitPattern))",
                       Self.rendererVersion, key.pixelSize]) : nil
            guard let row = exact ?? larger else { return }
            // SQLite hands integers back as `Int64`; reading them as `Int` silently failed every
            // hit even though the registration was there.
            //
            // 每一次下标都先判长度：`file_key` 那一列是后加的，任何一个只取了六列的旧查询走到这里
            // 都会直接数组越界崩溃（实测启动即崩，`Array._checkSubscript` 断言）。判一次长度比
            // 事后回想"哪条 SQL 少了一列"便宜得多。
            guard row.count >= 7, let relative = row[0] as? String,
                  let widthValue = row[1] as? Int64, let heightValue = row[2] as? Int64 else { return }
            found = Registration(key: row[6] as? String ?? hash(of: key), relativePath: relative, width: Int(widthValue),
                                 height: Int(heightValue),
                                 isQuick: (row[3] as? String) == ThumbnailSource.embedded.rawValue,
                                 sourceDimensions: (row[4] as? Int64).flatMap { w in
                                     (row[5] as? Int64).map { (Int(w), Int($0)) }
                                 })
        }
        return found
    }

    /// Removes a registration and its picture, from any thread.
    private func drop(key: String, relativePath: String, bytes: Int64?) {
        queue.async { [weak self] in
            guard let self else { return }
            let allocated = bytes ?? (self.query("SELECT allocated_bytes FROM cached_images "
                                                 + "WHERE file_key = ?", bind: [key])?[0] as? Int64) ?? 0
            self.subtract(allocated)
            self.execute("DELETE FROM cached_images WHERE file_key = ?", bind: [key])
            try? FileManager.default.removeItem(at: self.thumbsRoot.appendingPathComponent(relativePath))
        }
    }

    /// Whether a picture exists without decoding it, for tests and diagnostics.
    public func contains(_ key: Key) -> Bool {
        stateLock.lock()
        let disabled = byteLimit <= 0
        stateLock.unlock()
        if disabled { return false }
        var found = false
        queue.sync { found = query("SELECT 1 FROM cached_images WHERE file_key = ? LIMIT 1",
                                   bind: [hash(of: key)]) != nil }
        return found
    }

    public var allocatedBytes: Int64 {
        lock.lock(); defer { lock.unlock() }
        return allocated
    }

    public var entryCount: Int {
        var count = 0
        queue.sync {
            if let row = query("SELECT COUNT(*) FROM cached_images", bind: []),
               let value = row[0] as? Int64 {
                count = Int(value)
            }
        }
        return count
    }

    // MARK: - Writing

    /// Queues a picture for storage. Returns immediately: writing must never be on the path that
    /// puts a thumbnail on screen.
    /// Test hook: how many pictures were handed over, and how many reached the table.
    public private(set) var storeRequests = 0
    public private(set) var storeWrites = 0
    public private(set) var storeEncodeFailures = 0
    public private(set) var storeWriteFailures = 0

    private var pendingWriteBytes = 0
    private var pendingWriteKeys = Set<String>()
    public func store(_ entry: Entry) {
        // Encoding on the caller's thread would be paid by the scroll; the queue does both.
        let key = hash(of: Key(url: entry.url, pixelSize: entry.pixelSize,
                              stamp: (entry.fileSize, entry.modified)))
        let cost = entry.image.bytesPerRow * entry.image.height
        stateLock.lock()
        guard byteLimit > 0 else {
            stateLock.unlock()
            return
        }
        storeRequests += 1
        guard !pendingWriteKeys.contains(key), pendingWriteBytes + cost <= 256 * 1024 * 1024 else {
            stateLock.unlock(); return
        }
        pendingWriteKeys.insert(key); pendingWriteBytes += cost
        stateLock.unlock()
        writer.async { [self] in
            write(entry)
            stateLock.lock()
            pendingWriteKeys.remove(key); pendingWriteBytes -= cost
            stateLock.unlock()
        }
    }

    /// Blocks until everything queued so far has been written. Tests and quit only.
    @discardableResult
    public func flush() -> Bool {
        writer.sync {}
        queue.sync {}
        return true
    }

    private func write(_ entry: Entry) {
        stateLock.lock()
        let disabled = byteLimit <= 0
        stateLock.unlock()
        guard !disabled else { return }
        guard let data = ThumbnailCache.encode(entry.image) else {
            storeEncodeFailures += 1
            return
        }
        let key = hash(of: Key(url: entry.url, pixelSize: entry.pixelSize,
                              stamp: (entry.fileSize, entry.modified)))
        let relative = relativePath(for: key).replacingOccurrences(of: ".jpg", with: Self.hasAlpha(entry.image) ? ".png" : ".jpg")
        let destination = thumbsRoot.appendingPathComponent(relative)
        do {
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            // Data.atomic publishes a complete new file, including the first cache write.
            try data.write(to: destination, options: .atomic)
        } catch {
            storeWriteFailures += 1
            return
        }
        queue.sync {
        let existing = query("SELECT allocated_bytes, cache_path FROM cached_images WHERE file_key = ?",
                             bind: [key])
        if let existing, let old = existing[0] as? Int64, let oldPath = existing[1] as? String {
            subtract(old)
            if oldPath != relative {
                try? FileManager.default.removeItem(at: thumbsRoot.appendingPathComponent(oldPath))
            }
        }
        execute("INSERT OR REPLACE INTO cached_images "
                + "(file_key, source_path_hash, source_version, purpose, pixel_width, pixel_height, "
                + "cache_path, renderer_version, allocated_bytes, last_used, source_width, source_height, "
                + "origin, source_path) "
                + "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                bind: [key, hash(of: entry.url.standardizedFileURL.path), version(of: entry),
                       entry.purpose.rawValue, entry.image.width, entry.image.height,
                       relative, ThumbnailCache.rendererVersion, Int64(data.count),
                       Date().timeIntervalSince1970, entry.sourceDimensions?.width, entry.sourceDimensions?.height,
                       entry.source.rawValue, entry.url.standardizedFileURL.path])
        storeWrites += 1
        add(Int64(data.count))
        reclaimIfNeeded()
        }
    }

    private func remove(key: String) {
        guard let row = query("SELECT cache_path, allocated_bytes FROM cached_images WHERE file_key = ?",
                              bind: [key]),
              let relative = row[0] as? String else { return }
        subtract(row[1] as? Int64 ?? 0)
        execute("DELETE FROM cached_images WHERE file_key = ?", bind: [key])
        try? FileManager.default.removeItem(at: thumbsRoot.appendingPathComponent(relative))
    }

    // MARK: - Reclaiming

    /// Oldest-used pictures first, until the cache is back under its limit. Only the table is
    /// walked; the source volume is never touched.
    private var reclamationTarget: Int64?
    private func reclaimIfNeeded() {
        stateLock.lock(); let limit = byteLimit; stateLock.unlock()
        if reclamationTarget == nil {
            guard allocatedBytes > limit else { return }
            reclamationTarget = limit * 4 / 5
        }
        guard let target = reclamationTarget else { return }
        // Yield the registration queue between small batches. A 20 GiB cache may have
        // thousands of victims; foreground hits must not wait for all of their deletions.
        for _ in 0..<32 {
            guard allocatedBytes > target else { reclamationTarget = nil; return }
            guard let row = query("SELECT file_key, cache_path, allocated_bytes FROM cached_images "
                                  + "ORDER BY last_used ASC LIMIT 1", bind: []),
                  let key = row[0] as? String else { reclamationTarget = nil; return }
            subtract(row[2] as? Int64 ?? 0)
            execute("DELETE FROM cached_images WHERE file_key = ?", bind: [key])
            if let relative = row[1] as? String {
                try? FileManager.default.removeItem(at: thumbsRoot.appendingPathComponent(relative))
            }
        }
        queue.async { [weak self] in self?.reclaimIfNeeded() }
    }

    // MARK: - Database plumbing

    private func open() {
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: thumbsRoot, withIntermediateDirectories: true)
        } catch {
            return
        }
        var handle: OpaquePointer?
        guard sqlite3_open_v2(databasePath, &handle,
                              SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
                              nil) == SQLITE_OK else { return }
        database = handle
        // Short transactions and a WAL: a cache write must never hold a lock long enough to matter.
        execute("PRAGMA journal_mode=WAL", bind: [])
        execute("PRAGMA synchronous=NORMAL", bind: [])
        execute("CREATE TABLE IF NOT EXISTS cached_images ("
                + "file_key TEXT PRIMARY KEY, source_path_hash TEXT NOT NULL, source_version TEXT NOT NULL, "
                + "purpose TEXT NOT NULL, pixel_width INTEGER NOT NULL, pixel_height INTEGER NOT NULL, "
                + "cache_path TEXT NOT NULL, renderer_version INTEGER NOT NULL, "
                + "allocated_bytes INTEGER NOT NULL, last_used REAL NOT NULL)", bind: [])
        // Additive migration: only generated geometry, never a directory/file listing.
        execute("ALTER TABLE cached_images ADD COLUMN source_width INTEGER", bind: [])
        execute("ALTER TABLE cached_images ADD COLUMN source_height INTEGER", bind: [])
        // Where the pixels came from, kept apart from `purpose` (which size they are).
        execute("ALTER TABLE cached_images ADD COLUMN origin TEXT", bind: [])
        // 明文源路径。光有哈希（`source_path_hash`）没法做前缀匹配，也就没法"只清理某棵目录树"。
        // 旧行这里是空的，由 `backfillSourcePaths()` 从缓存文件名还原。
        execute("ALTER TABLE cached_images ADD COLUMN source_path TEXT", bind: [])
        execute("CREATE INDEX IF NOT EXISTS cached_image_source ON cached_images(source_path_hash, source_version, renderer_version)", bind: [])
        execute("CREATE INDEX IF NOT EXISTS cached_image_recency ON cached_images(last_used)", bind: [])
        execute("CREATE INDEX IF NOT EXISTS cached_image_path ON cached_images(source_path)", bind: [])
        // A registration written by another renderer describes pixels this build must not reuse.
        execute("DELETE FROM cached_images WHERE renderer_version != ?",
                bind: [Int64(ThumbnailCache.rendererVersion)])
        backfillSourcePaths()
        if let row = query("SELECT COALESCE(SUM(allocated_bytes), 0) FROM cached_images", bind: []) {
            lock.lock(); allocated = row[0] as? Int64 ?? 0; lock.unlock()
        }
    }

    /// 给旧行补上明文路径。
    ///
    /// 缓存文件名（`cache_path`）里存着参与哈希的**路径 + 字节数**（`<path>|<size>|<mtime bits>`），
    /// 所以路径能从那儿还原出来；字节数只是个数字，不对应任何文件信息，不构成隐私问题。
    /// 还原不了的行（旧版本或人工改动过）直接留着空路径：它们只是没法按子树精确清理，不影响读取，
    /// 而且会被"清空缓存"和 20 GiB 上限的回收正常处理掉。
    private func backfillSourcePaths() {
        guard let rows = queryAll("SELECT file_key, cache_path FROM cached_images WHERE source_path IS NULL", bind: []) else { return }
        for row in rows {
            guard let key = row[0] as? String, let relative = row[1] as? String,
                  let path = Self.sourcePath(inCacheFileName: relative) else { continue }
            execute("UPDATE cached_images SET source_path = ? WHERE file_key = ?", bind: [path, key])
        }
    }

    /// 从缓存文件名还原源路径。文件名形如 `<path>|<size>|<modified-bits>`，路径本身可能含 `|`，
    /// 所以从**最后**两个分隔符处切。
    static func sourcePath(inCacheFileName relative: String) -> String? {
        let name = (relative as NSString).lastPathComponent
        let stem = (name as NSString).deletingPathExtension
        let parts = stem.components(separatedBy: "|")
        guard parts.count >= 3 else { return nil }
        let path = parts.dropLast(2).joined(separator: "|")
        return path.isEmpty ? nil : path
    }

    // MARK: - 按子树清理（硬刷新 / 设置页）

    /// 设置页改上限用：`0` 切换为仅内存模式并立刻清空已有落盘缩略图；正数上限改小后立刻触发后台按最久未用回收。
    public func setByteLimit(_ value: Int64) {
        let clamped = max(0, value)
        stateLock.lock()
        byteLimit = clamped
        stateLock.unlock()
        if clamped == 0 {
            _ = purgeAll()
            return
        }
        queue.async { [weak self] in
            guard let self else { return }
            self.reclamationTarget = nil
            self.reclaimIfNeeded()
        }
    }

    /// 目录树下面有多少条缓存、占多少字节。只查表，不碰磁盘。
    public func cachedSubtree(of directory: URL) -> (count: Int, bytes: Int64) {
        var result: (count: Int, bytes: Int64) = (0, 0)
        queue.sync {
            let prefix = Self.subtreePrefix(for: directory)
            guard let row = query("SELECT COUNT(*), COALESCE(SUM(allocated_bytes), 0) FROM cached_images "
                                  + "WHERE source_path = ? OR source_path LIKE ? ESCAPE '\\'",
                                  bind: [directory.standardizedFileURL.path, prefix]) else { return }
            result = (Int(row[0] as? Int64 ?? 0), row[1] as? Int64 ?? 0)
        }
        return result
    }

    /// 删掉某棵目录树下的缩略图（含它自身）。返回删掉的条数与释放的字节数。
    ///
    /// 这是硬刷新的核心：**只动这棵树**，别的目录的缓存原样留着。前缀匹配带上路径分隔符，
    /// 所以清理 `/a/b` 不会误伤 `/a/bc`。
    @discardableResult
    public func purgeSubtree(of directory: URL) -> (count: Int, bytes: Int64) {
        var removed = 0
        var freed: Int64 = 0
        queue.sync {
            let prefix = Self.subtreePrefix(for: directory)
            let path = directory.standardizedFileURL.path
            // 分批取：一次删几万行会把这条队列堵住，正在显示的缩略图就得等它。
            while true {
                guard let rows = queryAll("SELECT file_key, cache_path, allocated_bytes FROM cached_images "
                                          + "WHERE source_path = ? OR source_path LIKE ? ESCAPE '\\' LIMIT 64",
                                          bind: [path, prefix]), !rows.isEmpty else { break }
                for row in rows {
                    guard let key = row[0] as? String, let relative = row[1] as? String else { continue }
                    let bytes = row[2] as? Int64 ?? 0
                    subtract(bytes)
                    execute("DELETE FROM cached_images WHERE file_key = ?", bind: [key])
                    try? FileManager.default.removeItem(at: thumbsRoot.appendingPathComponent(relative))
                    removed += 1; freed += bytes
                }
            }
            reclamationTarget = nil
        }
        return (removed, freed)
    }

    /// 清空整个缓存：索引和 JPEG 一起删，然后重建空表。
    @discardableResult
    public func purgeAll() -> (count: Int, bytes: Int64) {
        var removed = 0
        var freed: Int64 = 0
        queue.sync {
            if let row = query("SELECT COUNT(*), COALESCE(SUM(allocated_bytes), 0) FROM cached_images", bind: []) {
                removed = Int(row[0] as? Int64 ?? 0)
                freed = row[1] as? Int64 ?? 0
            }
            execute("DELETE FROM cached_images", bind: [])
            lock.lock(); allocated = 0; lock.unlock()
            reclamationTarget = nil
            try? FileManager.default.removeItem(at: thumbsRoot)
            try? FileManager.default.createDirectory(at: thumbsRoot, withIntermediateDirectories: true)
        }
        return (removed, freed)
    }

    /// 按"来源目录"统计：进了哪些目录、各占多少。设置页拿它列清单。
    public func topLevelUsage() -> [(path: String, count: Int, bytes: Int64)] {
        var out: [(path: String, count: Int, bytes: Int64)] = []
        queue.sync {
            guard let rows = queryAll("SELECT source_path, COUNT(*), COALESCE(SUM(allocated_bytes), 0) "
                                      + "FROM cached_images WHERE source_path IS NOT NULL "
                                      + "GROUP BY source_path ORDER BY SUM(allocated_bytes) DESC", bind: []) else { return }
            var folded: [String: (count: Int, bytes: Int64)] = [:]
            for row in rows {
                guard let path = row[0] as? String else { continue }
                let directory = (path as NSString).deletingLastPathComponent
                let count = Int(row[1] as? Int64 ?? 0)
                let bytes = row[2] as? Int64 ?? 0
                var current = folded[directory] ?? (0, 0)
                current.count += count; current.bytes += bytes
                folded[directory] = current
            }
            out = folded.map { (path: $0.key, count: $0.value.count, bytes: $0.value.bytes) }
                .sorted { $0.bytes > $1.bytes }
        }
        return out
    }

    /// 缓存的落盘位置，设置页"在访达中显示"要用。
    public var cacheRoot: URL { root }

    private static func subtreePrefix(for directory: URL) -> String {
        var path = directory.standardizedFileURL.path
        if !path.hasSuffix("/") { path += "/" }
        // LIKE 的特殊字符要转义，否则目录名里的 `%` 会变成通配符。
        let escaped = path
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
        return escaped + "%"
    }

    @discardableResult
    private func execute(_ sql: String, bind: [Any?]) -> Bool {
        guard let db = database else { return false }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(statement) }
        bindValues(statement, bind)
        return sqlite3_step(statement) == SQLITE_DONE
    }

    /// One row, or `nil`. Columns are read as `String`/`Int64`/`Double`.
    private func query(_ sql: String, bind: [Any?]) -> [Any?]? {
        guard let db = database else { return nil }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        bindValues(statement, bind)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        var row: [Any?] = []
        for index in 0..<sqlite3_column_count(statement) {
            switch sqlite3_column_type(statement, index) {
            case SQLITE_INTEGER: row.append(sqlite3_column_int64(statement, index))
            case SQLITE_FLOAT: row.append(sqlite3_column_double(statement, index))
            case SQLITE_TEXT: row.append(String(cString: sqlite3_column_text(statement, index)))
            default: row.append(nil)
            }
        }
        return row
    }

    private func queryAll(_ sql: String, bind: [Any?]) -> [[Any?]]? {
        guard let db = database else { return nil }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        bindValues(statement, bind)
        var rows: [[Any?]] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            var row: [Any?] = []
            for index in 0..<sqlite3_column_count(statement) {
                switch sqlite3_column_type(statement, index) {
                case SQLITE_INTEGER: row.append(sqlite3_column_int64(statement, index))
                case SQLITE_FLOAT: row.append(sqlite3_column_double(statement, index))
                case SQLITE_TEXT: row.append(String(cString: sqlite3_column_text(statement, index)))
                default: row.append(nil)
                }
            }
            rows.append(row)
        }
        return rows
    }

    private func bindValues(_ statement: OpaquePointer?, _ values: [Any?]) {        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case let text as String:
                // `SQLITE_TRANSIENT` is not optional here. With a nil destructor SQLite stores the
                // pointer it is handed and reads it when the statement runs — by which time the
                // temporary buffer is gone. Measured directly: binding "first"/"second"/
                // "embedded"/"fourth" to four columns made every column read back "fourth", and in
                // the cache it turned `purpose` into garbage. `SQLITE_TRANSIENT` makes SQLite copy
                // the bytes now.
                sqlite3_bind_text(statement, index, text, -1, ThumbnailCache.transient)
            case let number as Int64: sqlite3_bind_int64(statement, index, number)
            case let number as Int: sqlite3_bind_int64(statement, index, Int64(number))
            case let number as Double: sqlite3_bind_double(statement, index, number)
            default: sqlite3_bind_null(statement, index)
            }
        }
    }

    private func touch(key: String) {
        queue.async { [weak self] in
            self?.execute("UPDATE cached_images SET last_used = ? WHERE file_key = ?",
                bind: [Date().timeIntervalSince1970, key])
        }
    }

    private func add(_ bytes: Int64) {
        lock.lock(); allocated += bytes; lock.unlock()
    }

    private func subtract(_ bytes: Int64) {
        lock.lock(); allocated = max(0, allocated - bytes); lock.unlock()
    }

    // MARK: - Keys and encoding

    /// FNV-1a over everything that decides whether the same pixels would come out again.
    private func hash(of key: Key) -> String {
        var value: UInt64 = 0xcbf2_9ce4_8422_2325
        func mix(_ text: String) {
            for byte in text.utf8 {
                value ^= UInt64(byte)
                value = value &* 0x0000_0100_0000_01b3
            }
        }
        mix(key.path)
        mix("|\(key.fileSize)|\(String(key.modified.bitPattern))|\(key.pixelSize)")
        mix("|r\(ThumbnailCache.rendererVersion)")
        return String(value, radix: 16)
    }

    private func hash(of text: String) -> String {
        var value: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            value ^= UInt64(byte)
            value = value &* 0x0000_0100_0000_01b3
        }
        return String(value, radix: 16)
    }

    private func version(of entry: Entry) -> String {
        "\(entry.fileSize)|\(String(entry.modified.bitPattern))"
    }

    /// Two levels of two hex digits, so no directory grows to thousands of entries.
    private func relativePath(for key: String) -> String {
        let padded = key.count >= 4 ? key : String(repeating: "0", count: 4 - key.count) + key
        let first = String(padded.prefix(2))
        let second = String(padded.dropFirst(2).prefix(2))
        return "\(first)/\(second)/\(key).jpg"
    }

    /// JPEG, because a thumbnail is a photograph and the format is what every decoder on the system
    /// already reads fastest. Alpha would need PNG; no consumer of this cache draws transparency,
    /// and a source with alpha still encodes correctly onto a white background.
    private static func hasAlpha(_ image: CGImage) -> Bool {
        guard [.first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly].contains(image.alphaInfo) else { return false }
        // An opaque JPEG decoded into RGBA still has an alpha channel; only actual transparent
        // pixels require PNG. Inspect alpha on the encoder queue, never on the scroll path.
        var alpha = [UInt8](repeating: 255, count: image.width * image.height * 4)
        let drew = alpha.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        return !drew || stride(from: 3, to: alpha.count, by: 4).contains { alpha[$0] < 255 }
    }

    public static func encode(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, (hasAlpha(image) ? UTType.png : UTType.jpeg).identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [
            kCGImageDestinationLossyCompressionQuality: 0.86
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}
