import Foundation
import Darwin
import ImageIO
import SQLite3
import UniformTypeIdentifiers

/// 清理操作的实际结果。count 指移除的登记或目录份数，bytes 指删除的缓存文件大小。
public struct CacheMutationResult: Sendable {
    public internal(set) var count = 0
    public internal(set) var bytes: Int64 = 0
    public internal(set) var failures: [String] = []
    public var succeeded: Bool { failures.isEmpty }
    public init() {}

    mutating func recordFailure(_ message: String) {
        if !failures.contains(message) { failures.append(message) }
    }

    /// 已被系统回收的文件无需再清理，也不计入本次释放量。
    @discardableResult
    mutating func removeFile(_ file: CacheFile) -> Bool {
        do {
            return try file.remove()
        } catch {
            recordFailure(L("无法清理缓存文件（%@）", error.localizedDescription))
            return false
        }
    }
}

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
///   modification time, available file ID, the requested pixel size and the renderer version. Nothing here can list a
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

    /// Shared by the thumbnail wall and folder previews. List rows can also contribute metadata.
    public static let shared: ThumbnailCache = {
        let cache = ThumbnailCache()
        if BrowserStorage.isTesting {
            // Registered after the test root was created. Exit callbacks run
            // in reverse order, so SQLite is closed before that root is removed.
            atexit { ThumbnailCache.shared.closeTestDatabase() }
        }
        return cache
    }()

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
        public let stamp: MediaVersion
        public let sourceDimensions: (width: Int, height: Int)?
        /// Which of the two sizes this is. Registered so the table can say what a row is for, and
        /// so reclamation can prefer dropping the expensive large one first.
        public let purpose: ThumbnailTier
        let videoDuration: Double?

        public init(url: URL, pixelSize: Int, image: CGImage, source: ThumbnailSource = .full,
                    stamp: MediaVersion, sourceDimensions: (width: Int, height: Int)? = nil,
                    purpose: ThumbnailTier? = nil, videoDuration: Double? = nil) {
            self.url = url
            self.pixelSize = pixelSize
            self.image = image
            self.source = source
            self.stamp = stamp
            self.sourceDimensions = sourceDimensions
            self.videoDuration = videoDuration
            // The size decides the purpose; callers that already know it can say so.
            self.purpose = purpose ?? (pixelSize > ThumbnailTier.small.pixels ? .large : .small)
        }
    }

    /// Everything the cache needs to know about a request, all of it derivable from a live
    /// enumeration result.
    public struct Key: Hashable {
        public let path: String
        public let stamp: MediaVersion
        public let pixelSize: Int

        public init(url: URL, pixelSize: Int) {
            self.init(url: url, pixelSize: pixelSize, stamp: ThumbnailCache.stamp(of: url))
        }

        public init(url: URL, pixelSize: Int, stamp: MediaVersion) {
            self.path = url.browsingPath
            self.stamp = stamp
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
    public static func stamp(of url: URL) -> MediaVersion {
        guard url.isFileURL, let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return MediaVersion(size: -1, modified: -1)
        }
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? -1
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? -1
        return MediaVersion(size: size, modified: modified, fileID: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0)
    }

    /// `SQLITE_TRANSIENT`, which Swift cannot import from the C header because it is a macro.
    static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private let root: URL
    /// 上限和写入准入状态由 stateLock 保护。
    private var byteLimit: Int64
    public var currentByteLimit: Int64 {
        stateLock.lock(); defer { stateLock.unlock() }
        return byteLimit
    }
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
        guard let object = BrowserStorage.defaults.object(forKey: limitDefaultsKey) as? NSNumber else {
            return defaultLimitGiB
        }
        let value = max(0, object.intValue)
        return value <= Int64.max / 1_073_741_824 ? value : defaultLimitGiB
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
        if self.byteLimit > 0 {
            queue.async { [weak self] in self?.open() }
        }
    }

    deinit {
        // All queued operations retain the cache while touching SQLite. The last owner closes
        // the connection before a temporary cache directory can be removed.
        if let database { sqlite3_close_v2(database) }
    }

    /// Jobs can outlive the XCTest that owns a temporary directory.
    func closeTestDatabase() {
        precondition(BrowserStorage.isTesting)
        writer.sync {
            queue.sync {
                stateLock.withLock { byteLimit = 0 }
                if let database { sqlite3_close_v2(database); self.database = nil }
            }
        }
    }

    /// `~/Library/Caches/<bundle id>/Thumbnails`. Cache data belongs in Caches: the system may
    /// reclaim it, and a re-decode is the only cost.
    public static func defaultRoot() -> URL {
        BrowserStorage.cacheDirectory.appendingPathComponent("Thumbnails", isDirectory: true)
    }

    var databasePath: String { root.appendingPathComponent("thumbnails.sqlite").path }
    var thumbsRoot: URL { root.appendingPathComponent("thumbs", isDirectory: true) }

    // MARK: - 浏览摘要

    public static let photoMetadataDidChange = Notification.Name("RawGlance.photoMetadataDidChange")
    public static let photoMetadataDidClear = Notification.Name("RawGlance.photoMetadataDidClear")

    /// 缩略图尺寸不是摘要的一部分。手动补读及列表视图可能只有摘要，没有任何缓存位图。
    private struct MetadataKey: Hashable {
        let path: String
        let version: String

        init(_ item: MediaItem) {
            path = item.url.browsingPath
            version = item.version.cacheKey
        }

        init(path: String, version: String) {
            self.path = path
            self.version = version
        }
    }

    // 下列状态只在 SQLite 登记队列上访问。保留有限的会话缓存，禁止重新开启磁盘后回写旧值。
    private var memoryMetadata = [MetadataKey: PhotoMetadata]()
    private var pendingMetadata = [MetadataKey: (MediaItem, PhotoMetadata)]()
    private var metadataNotificationScheduled = false

    /// 统计仅含落盘的摘要。逻辑字节已经包含在 allocatedBytes 内。
    public var photoMetadataBytes: Int64 {
        queue.sync { query("SELECT SUM(allocated_bytes) FROM photo_metadata", bind: [])?[0] as? Int64 ?? 0 }
    }

    public var photoMetadataCount: Int {
        queue.sync { Int(query("SELECT COUNT(*) FROM photo_metadata", bind: [])?[0] as? Int64 ?? 0) }
    }

    /// 在后台调用。仅查本机缓存，不 stat 原件，也不按每张图分别打开文件。
    public func photoMetadata(for items: [MediaItem],
                              shouldContinue: () -> Bool = { true }) -> [URL: PhotoMetadata] {
        var output = [URL: PhotoMetadata]()
        for start in stride(from: 0, to: items.count, by: 256) {
            guard shouldContinue() else { break }
            let slice = items[start..<min(start + 256, items.count)]
            let keys = slice.compactMap { $0.isDirectory ? nil : (MetadataKey($0), $0.url) }
            queue.sync {
                let missing = keys.compactMap { memoryMetadata[$0.0] == nil ? $0.0 : nil }
                let stored = readMetadata(missing)
                var hits: [MetadataKey] = []
                for (key, url) in keys {
                    if let value = memoryMetadata[key] ?? stored[key] {
                        if memoryMetadata[key] == nil { rememberMetadata(value, for: key) }
                        output[url] = value
                        hits.append(key)
                    }
                }
                touchMetadata(hits)
            }
        }
        return output
    }

    /// 照片墙、列表和文件夹拼贴只排队，不等待编码或磁盘写入。
    public func storePhotoMetadata(_ metadata: PhotoMetadata, for item: MediaItem) {
        guard !item.isDirectory else { return }
        queue.async { [self] in
            mergeMetadata([(item, metadata)])
            if currentByteLimit > 0 && allocatedBytes > currentByteLimit {
                writer.async { [self] in reclaimMetadataIfNeeded() }
            }
        }
    }

    /// 用户主动补读时由后台调用。按批次合并，不把空字段当成删除。
    public func mergePhotoMetadata(_ updates: [(MediaItem, PhotoMetadata)]) {
        for start in stride(from: 0, to: updates.count, by: 256) {
            let batch = Array(updates[start..<min(start + 256, updates.count)])
            queue.sync { mergeMetadata(batch) }
        }
        if currentByteLimit > 0 && allocatedBytes > currentByteLimit {
            writer.sync { reclaimMetadataIfNeeded() }
        }
    }

    private func reclaimMetadataIfNeeded() {
        let limit = currentByteLimit
        if limit > 0 && allocatedBytes > limit {
            _ = deleteEntries(until: limit / 5 * 4)
        }
    }

    private func rememberMetadata(_ value: PhotoMetadata, for key: MetadataKey) {
        if memoryMetadata.count >= 65_536 && memoryMetadata[key] == nil {
            for old in Array(memoryMetadata.keys.prefix(4_096)) { memoryMetadata.removeValue(forKey: old) }
        }
        memoryMetadata[key] = value
    }

    /// 按文件版本批量更新近期命中。每条摘要每小时最多因读取更新一次，不因刷新界面重复写盘。
    private func touchMetadata(_ hits: [MetadataKey]) {
        guard !hits.isEmpty, currentByteLimit > 0 else { return }
        let now = Date().timeIntervalSince1970
        var arguments: [Any?] = [now, now - 3_600]
        for hit in hits {
            arguments.append(hit.path)
            arguments.append(hit.version)
        }
        let values = Array(repeating: "(?,?)", count: hits.count).joined(separator: ",")
        execute("UPDATE photo_metadata SET last_used = ? WHERE last_used < ? "
                + "AND (source_path, source_version) IN (VALUES \(values))", bind: arguments)
    }

    private func readMetadata(_ keys: [MetadataKey]) -> [MetadataKey: PhotoMetadata] {
        guard currentByteLimit > 0, !keys.isEmpty else { return [:] }
        // capture_day 沿用原有文本列。旧记录只有日期，新记录可以包含完整的相机当地时间。
        let placeholders = Array(repeating: "?", count: keys.count).joined(separator: ",")
        let rows = queryAll("SELECT source_path, source_version, camera, lens, capture_day, live_id, inspected "
            + "FROM photo_metadata WHERE source_path IN (\(placeholders))", bind: keys.map(\.path)) ?? []
        var values = [MetadataKey: PhotoMetadata]()
        for row in rows {
            guard let path = row[0] as? String, let version = row[1] as? String else { continue }
            values[MetadataKey(path: path, version: version)] = PhotoMetadata(
                camera: row[2] as? String, lens: row[3] as? String, date: row[4] as? String,
                liveID: row[5] as? String, inspected: row[6] as? Int64 == 1)
        }
        return values
    }

    private func mergeMetadata(_ batch: [(MediaItem, PhotoMetadata)]) {
        let pairs = batch.filter { !$0.0.isDirectory }.map { (MetadataKey($0.0), $0.0, $0.1) }
        let persist = currentByteLimit > 0 && database != nil
        var disk = persist ? readMetadata(pairs.map { $0.0 }) : [:]
        let transaction = persist && pairs.count > 1 && execute("BEGIN", bind: [])
        var delta: Int64 = 0
        for (key, item, update) in pairs {
            let previous = memoryMetadata[key] ?? disk[key]
            let value = previous?.merging(update) ?? update
            rememberMetadata(value, for: key)
            if previous != value { pendingMetadata[key] = (item, value) }

            // 持久化只允许合并本次提交与磁盘现值，不能把仅内存期间的字段复制出来。
            guard persist else { continue }
            let old = disk[key]
            let stored = old?.merging(update) ?? update
            guard stored != old else { continue }
            let size = metadataCost(stored, key: key)
            if execute("INSERT OR REPLACE INTO photo_metadata "
                    + "(source_path, source_version, camera, lens, capture_day, live_id, inspected, last_used, allocated_bytes) "
                    + "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
                    bind: [key.path, key.version, stored.camera, stored.lens, stored.captureTimestamp, stored.liveID,
                           stored.inspected ? 1 : 0, Date().timeIntervalSince1970, size]) {
                delta += size - (old.map { metadataCost($0, key: key) } ?? 0)
                disk[key] = stored
            }
        }
        if transaction && !execute("COMMIT", bind: []) {
            execute("ROLLBACK", bind: [])
        } else if delta != 0 {
            add(delta)
        }
        guard !pendingMetadata.isEmpty, !metadataNotificationScheduled else { return }
        metadataNotificationScheduled = true
        queue.asyncAfter(deadline: .now() + .milliseconds(80)) { [weak self] in
            guard let self else { return }
            self.metadataNotificationScheduled = false
            guard !self.pendingMetadata.isEmpty else { return }
            let updates = Array(self.pendingMetadata.values)
            self.pendingMetadata.removeAll(keepingCapacity: true)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                NotificationCenter.default.post(name: Self.photoMetadataDidChange, object: self,
                                                userInfo: ["updates": updates])
            }
        }
    }

    /// 与图片按编码后大小计费一致，摘要只计算逻辑内容，不把 SQLite 页和日志重复摊给每张图。
    private func metadataCost(_ value: PhotoMetadata, key: MetadataKey) -> Int64 {
        let strings = [value.camera, value.lens, value.captureTimestamp, value.liveID]
        return Int64(strings.reduce(key.path.utf8.count + key.version.utf8.count + 9) { $0 + ($1?.utf8.count ?? 0) })
    }

    private func forgetMetadata(in directory: URL?) {
        if let directory {
            let path = directory.browsingPath
            let prefix = path == "/" ? path : path + "/"
            memoryMetadata = memoryMetadata.filter { $0.key.path != path && !$0.key.path.hasPrefix(prefix) }
            pendingMetadata = pendingMetadata.filter { $0.key.path != path && !$0.key.path.hasPrefix(prefix) }
        } else {
            memoryMetadata.removeAll()
            pendingMetadata.removeAll()
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            NotificationCenter.default.post(name: Self.photoMetadataDidClear, object: self,
                                            userInfo: directory.map { ["directory": $0] })
        }
    }

    // MARK: - Lookup

    /// Synchronous on purpose: the pipeline calls this from its own worker, never from the main
    /// thread, and a miss has to be known before a decode starts.
    public func image(for key: Key) -> Hit? {
        image(for: key, listEdge: nil)
    }

    /// A row can use the wall's existing tile, even if the source image was
    /// smaller than the requested wall size. Never stat the original here.
    func rowImage(for item: MediaItem, edge: Int) -> Hit? {
        scaledWallImage(for: item, edge: min(ThumbnailTier.small.pixels, edge))
    }

    /// Reuse a versioned wall tile for a smaller panel without opening the original.
    public func scaledWallImage(for item: MediaItem, edge: Int) -> Hit? {
        guard edge > 0, edge <= ThumbnailTier.large.pixels else { return nil }
        let key = Key(url: item.url, pixelSize: ThumbnailTier.large.pixels, stamp: item.version)
        return image(for: key, listEdge: edge)
    }

    /// A lookup on the independent disk queue must never inspect a remote
    /// original, including the legacy case of a PNG tile for a .jpg source.
    func localWallImage(for item: MediaItem, edge: Int) -> Hit? {
        let key = Key(url: item.url, pixelSize: edge, stamp: item.version)
        return image(for: key, listEdge: nil, localOnly: true)
    }

    private func image(for key: Key, listEdge: Int?, localOnly: Bool = false) -> Hit? {
        stateLock.lock()
        let disabled = byteLimit <= 0
        stateLock.unlock()
        if disabled { return nil }
        guard let registration = registration(for: key) else { return nil }
        // Decoded off the table's queue, so several tiles can be read at once while the table stays
        // free for the next lookup.
        var result: Hit?
        reads.sync {
            guard let file = tile(for: registration.key, path: registration.relativePath) else {
                drop(registration)
                return
            }
            // Older builds could cache the transparent tail of a partial JPEG decode as PNG.
            // Confirm the source for these entries so transparent files keep their own cache.
            if file.name.hasSuffix(".png"), !key.path.hasPrefix("rawglance-ssh://") {
                let original = URL(fileURLWithPath: key.path, isDirectory: false)
                if Self.jpegExtensions.contains(original.pathExtension.lowercased()) {
                    guard listEdge == nil, !localOnly else { return }
                    guard let header = ThumbnailDecoder.readHead(url: original, limit: 3),
                          header.count == 3, !ThumbnailDecoder.isJPEG(header) else { return }
                }
            }
            guard MediaLimits.accepts(width: registration.width, height: registration.height,
                                      pixels: MediaLimits.previewPixels),
                  let data = try? file.read(maxBytes: 64 * 1024 * 1024),
                  ImageIntegrity.complete(data),
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let dimensions = MediaLimits.dimensions(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]),
                  dimensions.width == registration.width, dimensions.height == registration.height else {
                // The registration outlived its picture: drop it rather than hand back nothing
                // forever.
                drop(registration)
                return
            }
            let image: CGImage
            if let listEdge, max(dimensions.width, dimensions.height) > listEdge {
                guard let small = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: listEdge,
                    kCGImageSourceShouldCacheImmediately: true
                ] as CFDictionary), max(small.width, small.height) <= listEdge else { return }
                image = small
            } else {
                guard let full = CGImageSourceCreateImageAtIndex(source, 0, [
                    kCGImageSourceShouldCacheImmediately: true
                ] as CFDictionary), full.width == registration.width, full.height == registration.height else {
                    drop(registration)
                    return
                }
                image = full
            }
            touch(key: registration.key)
            result = Hit(image: image, pixelSize: max(image.width, image.height),
                         isQuick: registration.isQuick, sourceDimensions: registration.sourceDimensions)
        }
        return result
    }

    struct Registration {
        let rowID: Int64
        let lastUsed: Double
        let key: String
        let relativePath: String
        let width: Int
        let height: Int
        let isQuick: Bool
        let sourceDimensions: (width: Int, height: Int)?
    }

    /// Header-only lookup, off the main thread. Tied to the same version and
    /// eviction lifecycle as the corresponding poster, never probes the movie.
    func videoInfo(path: String, stamp: MediaVersion) -> VideoPosterInfo? {
        guard currentByteLimit > 0 else { return nil }
        return queue.sync {
            guard let row = query("SELECT video_duration, source_width, source_height FROM cached_images "
                + "WHERE source_path = ? AND source_version = ? AND renderer_version = ? AND video_duration > 0 LIMIT 1",
                bind: [path, stamp.cacheKey, Self.rendererVersion]),
                let duration = row[0] as? Double, let w = row[1] as? Int64, let h = row[2] as? Int64 else { return nil }
            let size = CGSize(width: Int(w), height: Int(h))
            let info = VideoPosterInfo(duration: duration, pixelSize: size)
            return info.hasDuration && MediaLimits.acceptsVideo(size) ? info : nil
        }
    }

    /// Fill older registrations without creating new rows or re-encoding a frame.
    func updateVideoInfo(_ info: VideoPosterInfo, path: String, stamp: MediaVersion) {
        guard currentByteLimit > 0, info.hasDuration, MediaLimits.acceptsVideo(info.pixelSize) else { return }
        queue.async { [self] in
            guard currentByteLimit > 0 else { return }
            execute("UPDATE cached_images SET video_duration = ?, source_width = ?, source_height = ? "
                + "WHERE source_path = ? AND source_version = ? AND renderer_version = ? AND video_duration IS NULL",
                bind: [info.duration, Int(info.pixelSize.width), Int(info.pixelSize.height), path, stamp.cacheKey,
                       Self.rendererVersion])
        }
    }

    /// The table row for a key, with no file IO.
    func registration(for key: Key) -> Registration? {
        var found: Registration?
        queue.sync {
            let columns = "SELECT cache_path, pixel_width, pixel_height, origin, source_width, source_height, file_key, rowid, last_used FROM cached_images "
            let exact = query(columns + "WHERE file_key = ? AND source_path = ? AND source_version = ? AND renderer_version = ? LIMIT 1",
                              bind: [hash(of: key), key.path, key.stamp.cacheKey, Self.rendererVersion])
            let larger = exact == nil ? query(columns + "WHERE source_path_hash = ? AND source_path = ? AND source_version = ? "
                + "AND renderer_version = ? AND origin != 'embedded' AND MAX(pixel_width, pixel_height) >= ? "
                + "ORDER BY pixel_width * pixel_height ASC LIMIT 1",
                bind: [hash(of: key.path), key.path, key.stamp.cacheKey,
                       Self.rendererVersion, key.pixelSize]) : nil
            guard let row = exact ?? larger else { return }
            guard row.count == 9, let relative = row[0] as? String,
                  let width = row[1] as? Int64, let height = row[2] as? Int64,
                  let fileKey = row[6] as? String, let rowID = row[7] as? Int64,
                  let lastUsed = row[8] as? Double else { return }
            var original: (Int, Int)?
            if let w = row[4] as? Int64, let h = row[5] as? Int64,
               MediaLimits.accepts(width: Int(w), height: Int(h)) {
                original = (Int(w), Int(h))
            }
            found = Registration(rowID: rowID, lastUsed: lastUsed, key: fileKey, relativePath: relative,
                                 width: Int(width), height: Int(height),
                                 isQuick: (row[3] as? String) == ThumbnailSource.embedded.rawValue,
                                 sourceDimensions: original)
        }
        return found
    }

    /// Removes a registration and its picture, from any thread.
    func drop(_ registration: Registration) {
        queue.async { [weak self] in
            guard let self else { return }
            let key = registration.key, path = registration.relativePath
            guard !self.stateLock.withLock({ self.pendingWriteKeys.contains(key) }),
                  let bytes = self.query("SELECT allocated_bytes FROM cached_images WHERE file_key = ? AND cache_path = ? AND rowid = ? AND last_used = ?",
                                         bind: [key, path, registration.rowID, registration.lastUsed])?[0] as? Int64,
                  self.execute("DELETE FROM cached_images WHERE file_key = ?", bind: [key]) else { return }
            self.subtract(max(0, bytes))
            _ = try? self.tile(for: key, path: path)?.remove()
        }
    }

    /// Whether a picture exists without decoding it, for tests and diagnostics.
    public func contains(_ key: Key) -> Bool {
        stateLock.lock()
        let disabled = byteLimit <= 0
        stateLock.unlock()
        if disabled { return false }
        var found = false
        queue.sync {
            found = query("SELECT 1 FROM cached_images WHERE file_key = ? AND source_path = ? AND source_version = ? AND renderer_version = ? LIMIT 1",
                          bind: [hash(of: key), key.path, key.stamp.cacheKey, Self.rendererVersion]) != nil
        }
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
    private var counters = (requests: 0, writes: 0, encodeFailures: 0, writeFailures: 0)
    public var storeRequests: Int { stateLock.withLock { counters.requests } }
    public var storeWrites: Int { stateLock.withLock { counters.writes } }
    public var storeEncodeFailures: Int { stateLock.withLock { counters.encodeFailures } }
    public var storeWriteFailures: Int { stateLock.withLock { counters.writeFailures } }

    // Queued encodes retain whole decoded images. Bound the backlog separately
    // and drop optional image writes instead of stalling a view under pressure.
    private var pressure: MemoryPressureLevel = .normal
    private let normalWriteLimit = ProcessInfo.processInfo.physicalMemory <= 8 * 1_073_741_824
        ? 64 * 1024 * 1024 : 256 * 1024 * 1024

    public func setMemoryPressure(_ level: MemoryPressureLevel) {
        stateLock.lock()
        pressure = level
        stateLock.unlock()
        if level == .critical {
            queue.async { [weak self] in
                guard let self, self.database != nil, self.currentByteLimit > 0 else { return }
                self.memoryMetadata.removeAll()
            }
        }
    }

    private var pendingWriteBytes = 0
    private var pendingWriteKeys = Set<String>()
    public func store(_ entry: Entry) {
        // Encoding on the caller's thread would be paid by the scroll; the queue does both.
        let key = hash(of: Key(url: entry.url, pixelSize: entry.pixelSize,
                              stamp: entry.stamp))
        let (cost, overflow) = entry.image.bytesPerRow.multipliedReportingOverflow(by: entry.image.height)
        guard !overflow else { return }
        stateLock.lock()
        guard byteLimit > 0 else {
            stateLock.unlock()
            return
        }
        counters.requests += 1
        let limit = pressure == .normal ? normalWriteLimit : 24 * 1024 * 1024
        guard pressure != .critical, !pendingWriteKeys.contains(key), cost <= limit - pendingWriteBytes else {
            stateLock.unlock(); return
        }
        pendingWriteKeys.insert(key); pendingWriteBytes += cost
        // 准入和排队必须连续。清理与限额变更也经过 writer，不能越过已经获准的旧写入。
        writer.async { [self] in
            write(entry)
            stateLock.lock()
            pendingWriteKeys.remove(key); pendingWriteBytes -= cost
            stateLock.unlock()
        }
        stateLock.unlock()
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
        let disabled = byteLimit <= 0 || pressure == .critical
        stateLock.unlock()
        guard !disabled else { return }
        // The pending key is already visible to drop(). Cross the registration queue
        // before touching the tile: a drop which previously passed its guard must
        // finish unlinking the old file first. A late reader must match the old row.
        guard queue.sync(execute: { database != nil }) else {
            stateLock.withLock { counters.writeFailures += 1 }
            return
        }
        guard let (data, suffix) = Self.encodeTile(entry.image) else {
            stateLock.withLock { counters.encodeFailures += 1 }
            return
        }
        let source = Key(url: entry.url, pixelSize: entry.pixelSize, stamp: entry.stamp)
        let key = hash(of: source)
        let relative = relativePath(for: key, suffix: suffix)
        guard let destination = tile(for: key, path: relative) else { return }
        do {
            try destination.write(data)
        } catch {
            stateLock.withLock { counters.writeFailures += 1 }
            return
        }
        queue.sync {
            let existing = query("SELECT allocated_bytes, cache_path FROM cached_images WHERE file_key = ?",
                                 bind: [key])
            guard execute("INSERT OR REPLACE INTO cached_images "
                    + "(file_key, source_path_hash, source_version, purpose, pixel_width, pixel_height, "
                    + "cache_path, renderer_version, allocated_bytes, last_used, source_width, source_height, "
                    + "origin, source_path, video_duration) "
                    + "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                    bind: [key, hash(of: source.path), entry.stamp.cacheKey,
                           entry.purpose.rawValue, entry.image.width, entry.image.height,
                           relative, ThumbnailCache.rendererVersion, Int64(data.count),
                           Date().timeIntervalSince1970, entry.sourceDimensions?.width, entry.sourceDimensions?.height,
                           entry.source.rawValue, source.path, entry.videoDuration]) else {
                stateLock.withLock { counters.writeFailures += 1 }
                _ = try? destination.remove()
                return
            }
            if let old = existing?[0] as? Int64 { subtract(old) }
            if let oldPath = existing?[1] as? String, oldPath != relative {
                _ = try? tile(for: key, path: oldPath)?.remove()
            }
            stateLock.withLock { counters.writes += 1 }
            add(Int64(data.count))
        }
        // 常规写入超限时预留余量。用户主动缩容只回收到指定额度。
        let limit = currentByteLimit
        if allocatedBytes > limit {
            _ = deleteEntries(until: limit / 5 * 4)
        }
    }

    // MARK: - Reclaiming

    private struct Eviction {
        let key: String
        let path: String?
        let version: String?
        let bytes: Int64
        let lastUsed: Double
        let removedFile: Bool
    }

    /// The writer serializes tile publication and reclamation. The database
    /// queue is free to serve other views during filesystem operations.
    private func deleteEntries(in directory: URL? = nil, until target: Int64 = 0) -> CacheMutationResult {
        var result = CacheMutationResult()
        let filter = directory.map(Self.subtreeFilter)
        let predicate = filter?.sql ?? ""
        let bind = filter?.bind ?? []
        let sql = "SELECT file_key, cache_path, allocated_bytes, last_used, NULL FROM cached_images " + predicate
            + "UNION ALL SELECT source_path, NULL, allocated_bytes, last_used, source_version FROM photo_metadata "
            + predicate + (directory == nil ? "ORDER BY last_used ASC " : "") + "LIMIT 64"
        while directory != nil || allocatedBytes > target {
            guard let rows = queue.sync(execute: { queryAll(sql, bind: bind + bind) }) else {
                result.recordFailure(L("无法读取缩略图缓存索引。"))
                break
            }
            var batch = [Eviction]()
            var remaining = allocatedBytes
            for row in rows {
                if directory == nil && remaining <= target { break }
                guard row.count == 5, let key = row[0] as? String, let bytes = row[2] as? Int64,
                      bytes >= 0, bytes <= 64 * 1024 * 1024, let used = row[3] as? Double,
                      (row[1] is String) != (row[4] is String) else {
                    result.recordFailure(L("缩略图缓存索引损坏。"))
                    break
                }
                let path = row[1] as? String
                var deleted = false
                if let path {
                    // Verify all components against the key, and leave failed
                    // removals registered so a later purge can retry safely.
                    do { deleted = try tile(for: key, path: path)?.remove() ?? false }
                    catch {
                        result.recordFailure(L("无法清理缓存文件（%@）", error.localizedDescription))
                        break
                    }
                }
                batch.append(Eviction(key: key, path: path, version: row[4] as? String,
                                      bytes: bytes, lastUsed: used, removedFile: deleted))
                remaining = max(0, remaining - bytes)
            }
            guard !batch.isEmpty else { break }
            let applied = queue.sync { commitEvictions(batch) }
            guard let applied else {
                result.recordFailure(L("无法更新缩略图缓存索引。"))
                break
            }
            result.bytes += applied.bytes
            result.count += applied.count
            if !result.succeeded || rows.count < 64 { break }
        }
        return result
    }

    /// Files may disappear before COMMIT. Failed transactions leave a cache
    /// miss that image(for:) can repair; account only for committed rows.
    private func commitEvictions(_ batch: [Eviction]) -> CacheMutationResult? {
        guard let db = database, execute("BEGIN IMMEDIATE", bind: []) else { return nil }
        var committed = false
        defer { if !committed { execute("ROLLBACK", bind: []) } }
        var result = CacheMutationResult()
        var total: Int64 = 0
        for entry in batch {
            if let version = entry.version {
                // Metadata writes do not use the tile writer. Keep any newer
                // value stored while a chunk of images was being unlinked.
                guard execute("DELETE FROM photo_metadata WHERE source_path = ? AND source_version = ? "
                              + "AND allocated_bytes = ? AND last_used = ?",
                              bind: [entry.key, version, entry.bytes, entry.lastUsed]) else { return nil }
            } else if let path = entry.path {
                guard execute("DELETE FROM cached_images WHERE file_key = ? AND cache_path = ?",
                              bind: [entry.key, path]) else { return nil }
            }
            // A concurrent lookup of a missing tile may have dropped it already.
            guard sqlite3_changes(db) == 1 else { continue }
            total += entry.bytes
            if entry.path != nil { result.count += 1 }
            if entry.version != nil || entry.removedFile { result.bytes += entry.bytes }
        }
        guard execute("COMMIT", bind: []) else { return nil }
        committed = true
        subtract(total)
        return result
    }

    // MARK: - Database plumbing

    private func open() {
        // SQLite 接受路径。先从确认过的根目录取真实路径，兼容系统 /var 别名，
        // 再禁止 SQLite 跟随链接，包括被替换的数据库本身。
        guard let path = try? CacheFile.withDirectory(root, create: true, { fd -> String in
            var resolved = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(fd, F_GETPATH, &resolved) == 0 else { throw POSIXError(.EIO) }
            return String(cString: resolved) + "/thumbnails.sqlite"
        }) else { return }
        var handle: OpaquePointer?
        guard sqlite3_open_v2(path, &handle,
                              SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW,
                              nil) == SQLITE_OK else {
            if let handle { sqlite3_close_v2(handle) }
            return
        }
        database = handle
        // Short transactions and a WAL: a cache write must never hold a lock long enough to matter.
        execute("PRAGMA journal_mode=WAL", bind: [])
        execute("PRAGMA synchronous=NORMAL", bind: [])
        let extraColumns = [("source_width", "INTEGER"), ("source_height", "INTEGER"),
                            ("origin", "TEXT"), ("source_path", "TEXT"), ("video_duration", "REAL")]
        let definitions = extraColumns.map { "\($0.0) \($0.1)" }.joined(separator: ", ")
        execute("CREATE TABLE IF NOT EXISTS cached_images ("
                + "file_key TEXT PRIMARY KEY, source_path_hash TEXT NOT NULL, source_version TEXT NOT NULL, "
                + "purpose TEXT NOT NULL, pixel_width INTEGER NOT NULL, pixel_height INTEGER NOT NULL, "
                + "cache_path TEXT NOT NULL, renderer_version INTEGER NOT NULL, "
                + "allocated_bytes INTEGER NOT NULL, last_used REAL NOT NULL, \(definitions))", bind: [])
        // 升级中断也可以按实际缺列继续。已升级的库只检查，不反复提交失败的 ALTER。
        if let columns = queryAll("PRAGMA table_info(cached_images)", bind: []) {
            let present = Set(columns.compactMap { $0[1] as? String })
            for (name, type) in extraColumns where !present.contains(name) {
                execute("ALTER TABLE cached_images ADD COLUMN \(name) \(type)", bind: [])
            }
        }
        execute("CREATE INDEX IF NOT EXISTS cached_image_source ON cached_images(source_path_hash, source_version, renderer_version)", bind: [])
        execute("CREATE INDEX IF NOT EXISTS cached_image_recency ON cached_images(last_used)", bind: [])
        execute("CREATE INDEX IF NOT EXISTS cached_image_path ON cached_images(source_path)", bind: [])
        execute("CREATE TABLE IF NOT EXISTS photo_metadata ("
                + "source_path TEXT NOT NULL, source_version TEXT NOT NULL, camera TEXT, lens TEXT, "
                + "capture_day TEXT, live_id TEXT, inspected INTEGER NOT NULL, last_used REAL NOT NULL, "
                + "allocated_bytes INTEGER NOT NULL, PRIMARY KEY(source_path, source_version))", bind: [])
        execute("CREATE INDEX IF NOT EXISTS photo_metadata_recency ON photo_metadata(last_used)", bind: [])
        // A registration written by another renderer describes pixels this build must not reuse.
        execute("DELETE FROM cached_images WHERE renderer_version != ?",
                bind: [Int64(ThumbnailCache.rendererVersion)])
        backfillSourcePaths()
        if let row = query("SELECT (SELECT COALESCE(SUM(allocated_bytes), 0) FROM cached_images)"
                           + " + (SELECT COALESCE(SUM(allocated_bytes), 0) FROM photo_metadata)", bind: []) {
            lock.lock(); allocated = row[0] as? Int64 ?? 0; lock.unlock()
        }
    }

    /// 给旧行补上明文路径。
    ///
    /// 缓存文件名（`cache_path`）里存着参与哈希的**路径 + 字节数**（`<path>|<size>|<mtime bits>`），
    /// 所以路径能从那儿还原出来；字节数只是个数字，不对应任何文件信息，不构成隐私问题。
    /// 还原不了的行保留空路径，按未命中处理，仍可由清空缓存和容量回收移除。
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

    /// 调用方从后台执行。返回时，切换前已提交的写入和本次清理均已结束。
    @discardableResult
    public func setByteLimit(_ value: Int64) -> CacheMutationResult {
        writer.sync {
            let limit = max(0, value)
            if limit > 0 {
                let ready = queue.sync {
                    if database == nil { open() }
                    return query("SELECT COUNT(*) FROM cached_images", bind: []) != nil
                }
                guard ready else {
                    var result = CacheMutationResult()
                    result.recordFailure(L("无法打开缩略图缓存，请检查磁盘空间与写入权限。"))
                    return result
                }
            }
            queue.sync {
                stateLock.lock()
                byteLimit = limit
                stateLock.unlock()
            }
            if limit == 0 { return clearDisk(disabling: true) }
            return deleteEntries(until: limit)
        }
    }

    /// 匹配自身和以“路径/”开头的后代。SQLite 默认 LIKE 会忽略英文大小写，
    /// 在区分大小写的 NAS 上会把两个相邻目录都算进去。
    private static func subtreeFilter(_ directory: URL) -> (sql: String, bind: [Any?]) {
        let paths = cachePathSpellings(directory.browsingPath)
        let predicate = "source_path = ? OR (source_path >= ? AND source_path < ?)"
        let clauses = Array(repeating: predicate, count: paths.count).joined(separator: " OR ")
        let values = paths.flatMap { path -> [String] in
            let base = path == "/" ? "" : path
            return [path, base + "/", base + "0"]
        }
        return ("WHERE " + clauses + " ", values)
    }

    public func cachedSubtree(of directory: URL) -> (count: Int, bytes: Int64) {
        queue.sync {
            let filter = Self.subtreeFilter(directory)
            guard let row = query("SELECT COUNT(cache_path), COALESCE(SUM(allocated_bytes), 0) FROM ("
                                  + "SELECT cache_path, allocated_bytes FROM cached_images " + filter.sql
                                  + "UNION ALL SELECT NULL, allocated_bytes FROM photo_metadata " + filter.sql + ")",
                                  bind: filter.bind + filter.bind) else { return (0, 0) }
            return (Int(row[0] as? Int64 ?? 0), row[1] as? Int64 ?? 0)
        }
    }

    @discardableResult
    public func purgeSubtree(of directory: URL) -> CacheMutationResult {
        writer.sync {
            defer { queue.sync { forgetMetadata(in: directory) } }
            if currentByteLimit == 0 && !FileManager.default.fileExists(atPath: databasePath) {
                return CacheMutationResult()
            }
            return deleteEntries(in: directory)
        }
    }

    @discardableResult
    public func purgeAll() -> CacheMutationResult {
        writer.sync {
            defer { queue.sync { forgetMetadata(in: nil) } }
            return clearDisk(disabling: currentByteLimit == 0)
        }
    }

    private func clearDisk(disabling: Bool) -> CacheMutationResult {
        // 首次打开数据库也在登记队列上，必须先拿到已有占用。
        queue.sync {}
        var result = deleteEntries()
        // 还要清理过期版本、或上次写入中断产生的未登记文件。
        guard result.succeeded else { return result }
        do { try removeUnregisteredTiles() }
        catch { result.recordFailure(L("无法清理缓存文件（%@）", error.localizedDescription)) }
        queue.sync {
            if disabling {
                if let db = database { sqlite3_close_v2(db); database = nil }
                for suffix in ["-wal", "-shm", "-journal", ""] {
                    do { try CacheFile(root: root, name: "thumbnails.sqlite" + suffix).remove() }
                    catch { result.recordFailure(L("无法清理缓存文件（%@）", error.localizedDescription)) }
                }
            } else if !execute("DELETE FROM cached_images", bind: []) || !execute("DELETE FROM photo_metadata", bind: []) {
                result.recordFailure(L("无法清空缩略图缓存索引。"))
            }
            if result.succeeded {
                lock.lock(); allocated = 0; lock.unlock()
            }
        }
        return result
    }

    /// 按"来源目录"统计：进了哪些目录、各占多少。设置页拿它列清单。
    public func topLevelUsage() -> [(path: String, count: Int, bytes: Int64)] {
        var out: [(path: String, count: Int, bytes: Int64)] = []
        queue.sync {
            guard let rows = queryAll("SELECT source_path, COUNT(cache_path), SUM(allocated_bytes) FROM ("
                                      + "SELECT source_path, cache_path, allocated_bytes FROM cached_images WHERE source_path IS NOT NULL "
                                      + "UNION ALL SELECT source_path, NULL, allocated_bytes FROM photo_metadata) "
                                      + "GROUP BY source_path", bind: []) else { return }
            func parent(_ path: String) -> String {
                // NSString normalizes the double slash in scheme://id. Keep the
                // URI spelling intact and stop at the library's own root.
                guard path.hasPrefix("rawglance-ssh://") else { return (path as NSString).deletingLastPathComponent }
                guard let slash = path.lastIndex(of: "/") else { return "" }
                let folder = path[..<slash]
                return folder.hasSuffix(":/") ? "" : String(folder)
            }
            var folded: [String: (count: Int, bytes: Int64)] = [:]
            for row in rows {
                guard let path = row[0] as? String else { continue }
                let directory = parent(path)
                let count = Int(row[1] as? Int64 ?? 0)
                let bytes = row[2] as? Int64 ?? 0
                var current = folded[directory] ?? (0, 0)
                current.count += count; current.bytes += bytes
                folded[directory] = current
            }
            // 只列有直接登记的目录，但每行数值必须和“包含子文件夹”的实际清理范围一致。
            // 遍历原始值，避免孙目录经过父目录后又被重复累计。
            var totals = folded
            for (path, usage) in folded {
                var ancestor = path
                while ancestor != "/" && !ancestor.isEmpty {
                    ancestor = parent(ancestor)
                    if totals[ancestor] != nil {
                        totals[ancestor]?.count += usage.count
                        totals[ancestor]?.bytes += usage.bytes
                    }
                }
            }
            out = totals.map { (path: $0.key, count: $0.value.count, bytes: $0.value.bytes) }
                .sorted { $0.bytes == $1.bytes ? $0.path < $1.path : $0.bytes > $1.bytes }
        }
        return out
    }

    public var cacheRoot: URL { root }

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
        var step = sqlite3_step(statement)
        while step == SQLITE_ROW {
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
            step = sqlite3_step(statement)
        }
        return step == SQLITE_DONE ? rows : nil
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
        mix("|\(key.stamp.cacheKey)|\(key.pixelSize)")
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

    /// Two levels of two hex digits, so no directory grows to thousands of entries.
    private func relativePath(for key: String, suffix: String = "jpg") -> String {
        let padded = key.count >= 4 ? key : String(repeating: "0", count: 4 - key.count) + key
        let first = String(padded.prefix(2))
        let second = String(padded.dropFirst(2).prefix(2))
        return "\(first)/\(second)/\(key).\(suffix)"
    }

    /// A database value alone must never authorize a read or an unlink. Only
    /// accept this renderer's two-level layout, with its exact key and suffix.
    private func tile(for key: String, path: String) -> CacheFile? {
        guard CacheFile.isHash(key) else { return nil }
        let jpeg = relativePath(for: key)
        guard path == jpeg || path == jpeg.dropLast(3) + "png" else { return nil }
        let parts = path.split(separator: "/").map(String.init)
        return CacheFile(root: root, folders: ["thumbs", parts[0], parts[1]], name: parts[2])
    }

    /// 只处理与当前生成规则完全匹配的孤立缩略图和未提交的临时文件。
    /// 保留意外放入的其他内容。目录仅在确实为空时由 unlinkat 移除。
    private func removeUnregisteredTiles() throws {
        func buckets(_ folders: [String]) throws -> [String] {
            try CacheFile.names(in: root, folders: folders).filter { $0.utf8.count == 2 && CacheFile.isHash($0) }
        }
        let firstLevel: [String]
        do { firstLevel = try buckets(["thumbs"]) }
        catch let error as POSIXError where error.code == .ENOENT { return }
        for first in firstLevel {
            for second in try buckets(["thumbs", first]) {
                let folders = ["thumbs", first, second]
                for name in try CacheFile.names(in: root, folders: folders) {
                    if CacheFile.isTemporary(name) {
                        try CacheFile(root: root, folders: folders, name: name).remove()
                    } else {
                        let key = (name as NSString).deletingPathExtension
                        try tile(for: key, path: first + "/" + second + "/" + name)?.remove()
                    }
                }
                try CacheFile(root: root, folders: ["thumbs", first], name: second).remove(emptyDirectory: true)
            }
            try CacheFile(root: root, folders: ["thumbs"], name: first).remove(emptyDirectory: true)
        }
        try CacheFile(root: root, name: "thumbs").remove(emptyDirectory: true)
    }

    /// 只有实际透明的像素需要 PNG。解码后的不透明 JPEG 也可能带有 alpha 通道。
    private static func hasAlpha(_ image: CGImage) -> Bool {
        guard [.first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly].contains(image.alphaInfo) else { return false }
        let (count, overflow) = image.width.multipliedReportingOverflow(by: image.height)
        guard !overflow else { return true }
        var alpha = [UInt8](repeating: 0, count: count)
        let drew = alpha.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: image.width, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue) else { return false }
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        return !drew || alpha.contains { $0 < 255 }
    }

    public static func encode(_ image: CGImage) -> Data? {
        encodeTile(image)?.data
    }

    private static func encodeTile(_ image: CGImage) -> (data: Data, suffix: String)? {
        let transparent = hasAlpha(image)
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, (transparent ? UTType.png : UTType.jpeg).identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [
            kCGImageDestinationLossyCompressionQuality: 0.86
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return (data as Data, transparent ? "png" : "jpg")
    }
}
