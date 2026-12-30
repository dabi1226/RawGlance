import Foundation

/// 目录清单缓存：**只记进过的目录**，一次枚举的结果落盘，下次进同一个目录直接读。
///
/// 为什么需要它：`getattrlistbulk` 在本地已经很快（百万文件约 1–3 秒），但网络卷每次调用都是一次
/// 往返，一百万个文件可能是 30 秒到几分钟。而且我们只**需要**缓存进过的目录——进根目录只写根目录
/// 那一份（树干），某个子目录被点开才写那一份（那根树枝），没进过的分支数据库里根本没有它的行，
/// 不存在"为了进根目录而预生成整棵树"这种行为。
///
/// 失效是四重的，从便宜到贵：
/// 0. **保鲜期（TTL，可关）**：刚扫过的清单在窗口内直接给，一次 I/O 都不做；
/// 1. **卷对不上**：换挂载点、拔盘重插之后不认旧清单；
/// 2. **目录自己的 mtime 变了**：增删文件会改它，一次 stat 就知道；
/// 3. **抽样校验**：目录 mtime 抓不到"某个文件被原地替换"，所以再抽查清单里前几个条目的大小和
///    修改时间，对不上就整份作废。
///
/// 缓存只是"让下一次快"，任何一步对不上都退回实时扫描，绝不会拿过期清单糊弄用户。
public final class DirectoryIndexCache {
    public static let shared = DirectoryIndexCache()

    /// 一份清单连同它的验证信息。
    public struct Entry: Codable {
        /// 这份清单是哪个目录的。空目录没有条目可参照，所以路径必须自己存一份。
        var directory: String
        var scannedAt: Date
        var volume: VolumeKind
        /// 枚举时目录自身的修改时间。
        var directoryModified: TimeInterval
        var items: [MediaItem]
    }

    /// 子目录四宫格拼贴用的前 8 项静态图轻量快照，靠父目录实时枚举出的子目录 `modified` 时间戳精确校验。
    private struct SampleEntry: Codable {
        var directoryModified: TimeInterval
        var items: [MediaItem]
        var accessed: TimeInterval? // 兼容未保存访问顺序的旧样本
    }

    private static let samplesFileName = "folder_samples.bin"
    /// 这是用于生成目录封面的少量候选，不是目录清单。达到上限时成批淘汰。
    static let sampleLimit = 2_048

    private let root: URL
    private let queue = DispatchQueue(label: "PhotoBrowser.directoryIndex", qos: .utility)
    private var memory: [String: Entry] = [:]
    // Only historical listings are evictable. A single large directory is
    // always kept whole, independently of the thumbnail bitmap budget.
    private var recency: [String] = []
    private var residentItems = 0
    private var pendingStores: [String: Date] = [:]
    private var folderSamples: [String: SampleEntry] = [:]
    /// 样本按整份字典写入。恢复磁盘缓存后，旧会话命中不应被另一目录的写入顺带存回磁盘。
    private var memoryOnlySamples = Set<String>()
    private var samplesLoaded = false
    private var sampleFlushToken: UUID?
    private let memoryLock = NSLock()
    private var persistsToDisk: Bool
    /// 确保文件被作废时，正在读取旧磁盘清单的线程不会随后把它放回内存。
    private var invalidationGeneration: UInt = 0

    private var stats = (hits: 0, misses: 0, stale: 0)
    public var hits: Int { memoryLock.withLock { stats.hits } }
    public var misses: Int { memoryLock.withLock { stats.misses } }
    public var staleDrops: Int { memoryLock.withLock { stats.stale } }

    private func cachedLocked(_ path: String) -> Entry? {
        guard let entry = memory[path] else { return nil }
        if recency.last != path {
            recency.removeAll { $0 == path }
            recency.append(path)
        }
        return entry
    }

    private func rememberLocked(_ entry: Entry) {
        let path = entry.directory
        residentItems -= memory.updateValue(entry, forKey: path)?.items.count ?? 0
        residentItems += entry.items.count
        recency.removeAll { $0 == path }
        recency.append(path)
        while recency.count > 1 && (recency.count > 64 || residentItems > 100_000) {
            residentItems -= memory.removeValue(forKey: recency.removeFirst())?.items.count ?? 0
        }
    }

    private func evictLocked(_ path: String) {
        residentItems -= memory.removeValue(forKey: path)?.items.count ?? 0
        recency.removeAll { $0 == path }
    }

    /// Memory pressure is not a purge. Pending disk writes and the current
    /// session's listing remain valid, even with disk persistence disabled.
    public func releaseHistory(keeping current: URL?) {
        let path = current?.browsingPath
        memoryLock.withLock {
            for other in recency where other != path { evictLocked(other) }
        }
    }

    public init(root: URL? = nil, persistsToDisk: Bool? = nil) {
        let resolvedPersistence = persistsToDisk ?? (root == nil ? ThumbnailCache.isDiskPersistenceEnabled : true)
        self.root = root ?? DirectoryIndexCache.defaultRoot()
        self.persistsToDisk = resolvedPersistence
        if resolvedPersistence {
            let root = self.root
            queue.async {
                try? CacheFile.withDirectory(root, create: true) { _ in }
                Self.removeStrayTemporaries(in: root)
            }
        }
    }

    public var diskPersistenceEnabled: Bool {
        memoryLock.lock(); defer { memoryLock.unlock() }
        return persistsToDisk
    }

    /// 和写入共用串行队列。关闭仅清磁盘，保留当前会话的清单；回滚一次失败的开启无需清理。
    @discardableResult
    public func setDiskPersistenceEnabled(_ enabled: Bool, clearDiskOnDisable: Bool = true) -> CacheMutationResult {
        queue.sync {
            var result = CacheMutationResult()
            if enabled {
                do {
                    try CacheFile.withDirectory(root, create: true) { _ in }
                } catch {
                    result.recordFailure(L("无法创建目录缓存（%@）", error.localizedDescription))
                    return result
                }
            }
            memoryLock.lock()
            persistsToDisk = enabled
            if !enabled {
                pendingStores.removeAll()
                memoryOnlySamples = Set(folderSamples.keys)
                sampleFlushToken = nil
            }
            memoryLock.unlock()
            if !enabled && clearDiskOnDisable { return purge(onDiskOnly: true) }
            return result
        }
    }

    public static func defaultRoot() -> URL {
        BrowserStorage.cacheDirectory.appendingPathComponent("DirectoryIndex", isDirectory: true)
    }

    public struct Snapshot {
        public let items: [MediaItem]
        public let volume: VolumeKind
        public let isFresh: Bool
    }

    public var cacheRoot: URL { root }

    /// 纯内存快照探测：零磁盘与网络 I/O，供导航入口决定能否瞬时铺出已知清单。
    public func memorySnapshot(for directory: URL) -> Snapshot? {
        let path = directory.browsingPath
        memoryLock.lock()
        let entry = cachedLocked(path)
        memoryLock.unlock()
        guard let entry else { return nil }
        return Snapshot(items: entry.items, volume: entry.volume,
                        isFresh: Self.freshnessEnabled && Self.isFresh(entry, now: Date()))
    }

    /// 本机缓存快照（内存 + 本机 SSD plist）：绝不触碰目标挂载卷，供网络目录先上屏、后台再核实。
    public func localSnapshot(for directory: URL) -> Snapshot? {
        let path = directory.browsingPath
        guard let entry = load(path: path) else { return nil }
        return Snapshot(items: entry.items, volume: entry.volume,
                        isFresh: Self.freshnessEnabled && Self.isFresh(entry, now: Date()))
    }

    /// 命中就返回清单，没命中（或验证不过）返回 nil。**阻塞**，只在扫描队列上调用。
    public func listing(for directory: URL, validate: Bool = true) -> [MediaItem]? {
        let path = directory.browsingPath
        guard var entry = load(path: path) else {
            memoryLock.withLock { stats.misses += 1 }
            return nil
        }
        // 保鲜期（TTL）：**不花任何 I/O** 的闸门。
        if validate, Self.freshnessEnabled, Self.isFresh(entry, now: Date()) {
            memoryLock.withLock { stats.hits += 1 }
            return entry.items
        }
        func stale() -> [MediaItem]? {
            memoryLock.withLock { stats.stale += 1; stats.misses += 1 }
            remove(path: path, scannedAt: entry.scannedAt)
            return nil
        }
        if directory.isSSHLibrary { return nil } // Expired snapshots need a fresh SSH listing.
        let liveVolume = VolumeKind.of(directory)
        guard entry.volume == liveVolume, let live = Self.directoryModified(directory),
              abs(live - entry.directoryModified) < 0.001 else { return stale() }
        // 网络卷只做目录 mtime 单次校验，避免每次过保鲜期又串行发 8 次文件 stat 往返；
        // 本地/外置卷 stat 仅微秒级，继续保留前 8 个文件抽样以捕获原地改写。
        if liveVolume != .network, !Self.samplesStillMatch(entry.items, in: directory) {
            return stale()
        }
        memoryLock.lock()
        // 网络验证期间，清理或更新后的清单不能被旧结果重新覆盖。
        guard memory[path]?.scannedAt == entry.scannedAt else {
            stats.misses += 1
            memoryLock.unlock()
            return nil
        }
        entry.scannedAt = Date()
        memory[path] = entry
        stats.hits += 1
        memoryLock.unlock()
        return entry.items
    }

    /// 清单的保鲜期开关与窗口长度，设置页可改，存在 `UserDefaults` 里。
    public static let freshnessKey = "DirectoryIndexFreshnessSeconds"

    /// 0 表示关闭：每次进目录都验证。默认 30 秒。
    public static var freshness: TimeInterval {
        if BrowserStorage.defaults.object(forKey: freshnessKey) == nil { return 30 }
        return TimeInterval(BrowserStorage.defaults.integer(forKey: freshnessKey))
    }

    public static var freshnessEnabled: Bool { freshness > 0 }

    static func isFresh(_ entry: Entry, now: Date) -> Bool {
        let window = freshness
        guard window > 0 else { return false }
        let age = now.timeIntervalSince(entry.scannedAt)
        return age >= 0 && age < window
    }

    /// 枚举完之后写一份。`directoryModified` 用枚举**之后**再取一次的值，避免把扫描期间的改动漏掉。
    public func store(_ items: [MediaItem], for directory: URL) {
        store(Self.prepareEntry(items, for: directory, volume: VolumeKind.of(directory)))
    }

    /// 在扫描队列取目录属性。等到扫描结果仍是当前目录时，再发布这份清单。
    public static func prepareEntry(_ items: [MediaItem], for directory: URL, volume: VolumeKind) -> Entry {
        Entry(directory: directory.browsingPath, scannedAt: Date(), volume: volume,
              directoryModified: directoryModified(directory) ?? 0, items: items)
    }

    public func store(_ entry: Entry) {
        let path = entry.directory
        memoryLock.lock()
        defer { memoryLock.unlock() }
        rememberLocked(entry)
        guard persistsToDisk else { return }
        pendingStores[path] = entry.scannedAt
        queue.async { [self] in
            // 内存淘汰不应丢失已排队的落盘请求。显式失效、替换和关闭缓存则撤销它。
            let current = memoryLock.withLock {
                guard pendingStores[path] == entry.scannedAt else { return false }
                pendingStores[path] = nil
                return persistsToDisk
            }
            guard current else { return }
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            guard let data = try? encoder.encode(entry) else { return }
            try? CacheFile(root: root, name: Self.fileName(for: path)).write(data)
        }
    }

    /// 复用本机已有的子目录图片采样（由父目录实时扫出的子目录 `directoryModified` 校验）：
    /// 命中时完全省去跨 SMB 打开子目录跑 `getattrlistbulk` 的网络往返；子目录一旦增删改名文件，`directoryModified` 变化即自动失效。
    public func cachedFolderSample(for directory: URL, directoryModified: TimeInterval) -> [MediaItem]? {
        guard directoryModified > 0 else { return nil }
        let path = directory.browsingPath
        func candidates(_ fullEntry: Entry) -> [MediaItem]? {
            guard abs(fullEntry.directoryModified - directoryModified) < 0.000001 else { return nil }
            let stills = fullEntry.items.lazy.filter { !$0.isDirectory && ($0.kind == .image || $0.kind == .raw) }
            let regular = stills.filter { $0.kind == .image }
            let first = Array(regular.prefix(8))
            return first.count >= 4 ? first : Array(stills.prefix(8))
        }
        // A compact sample is enough. Avoid decoding a large listing from disk
        // unless both the in-memory listing and this sample missed.
        if let entry = memoryLock.withLock({ cachedLocked(path) }), let items = candidates(entry) {
            return items
        }
        ensureSamplesLoaded()
        let hit = memoryLock.withLock { () -> SampleEntry? in
            guard let candidate = folderSamples[path],
                  abs(candidate.directoryModified - directoryModified) < 0.000001 else { return nil }
            folderSamples[path]?.accessed = Date.timeIntervalSinceReferenceDate
            return candidate
        }
        let prefix = path == "/" ? "/" : path + "/"
        if let hit, hit.items.count <= 8, hit.items.allSatisfy({
            Self.isDirectChild($0, prefix: prefix) && !$0.isDirectory && ($0.kind == .raw || $0.kind == .image)
        }) { return hit.items }
        return load(path: path).flatMap(candidates)
    }

    public func storeFolderSample(_ items: [MediaItem], for directory: URL, directoryModified: TimeInterval) {
        guard directoryModified > 0, items.count <= 8 else { return }
        let path = directory.browsingPath
        ensureSamplesLoaded()
        memoryLock.lock(); defer { memoryLock.unlock() }
        folderSamples[path] = SampleEntry(directoryModified: directoryModified, items: items,
                                          accessed: Date.timeIntervalSinceReferenceDate)
        if persistsToDisk { memoryOnlySamples.remove(path) }
        else { memoryOnlySamples.insert(path) }
        if folderSamples.count > Self.sampleLimit {
            Self.trimSamples(&folderSamples, to: Self.sampleLimit * 7 / 8)
            memoryOnlySamples.formIntersection(folderSamples.keys)
        }
        scheduleSampleFlushLocked()
    }

    private static func trimSamples(_ entries: inout [String: SampleEntry], to limit: Int) {
        let excess = entries.count - limit
        guard excess > 0 else { return }
        let oldest = entries.sorted { ($0.value.accessed ?? 0) < ($1.value.accessed ?? 0) }
        for entry in oldest.prefix(excess) { entries.removeValue(forKey: entry.key) }
    }

    private func scheduleSampleFlushLocked() {
        guard persistsToDisk, sampleFlushToken == nil else { return }
        let token = UUID()
        sampleFlushToken = token
        queue.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            // 清理、作废或禁用磁盘可能已提前提交，无需再编码整份字典。
            guard let self, self.memoryLock.withLock({ self.sampleFlushToken == token }) else { return }
            self.flushFolderSamplesToDisk()
        }
    }

    private func ensureSamplesLoaded() {
        guard !memoryLock.withLock({ samplesLoaded }) else { return }
        queue.sync { loadSamplesOnQueue() }
    }

    /// 仅在缓存队列上首次读取。等待磁盘和解码大字典期间不占用前台查询清单的锁。
    private func loadSamplesOnQueue() {
        let shouldRead = memoryLock.withLock { () -> Bool in
            if !persistsToDisk { samplesLoaded = true }
            return !samplesLoaded
        }
        guard shouldRead else { return }
        let data = try? CacheFile(root: root, name: Self.samplesFileName).read()
        var decoded = data.flatMap { try? PropertyListDecoder().decode([String: SampleEntry].self, from: $0) } ?? [:]
        let oversized = decoded.count > Self.sampleLimit
        if oversized { Self.trimSamples(&decoded, to: Self.sampleLimit) }
        memoryLock.withLock {
            folderSamples = decoded
            samplesLoaded = true
            if oversized { scheduleSampleFlushLocked() }
        }
    }

    @discardableResult
    private func flushFolderSamplesToDisk() -> CacheMutationResult {
        memoryLock.lock()
        sampleFlushToken = nil
        let shouldPersist = persistsToDisk
        let samples = folderSamples
        let excluded = memoryOnlySamples
        memoryLock.unlock()
        var result = CacheMutationResult()
        guard shouldPersist else { return result }
        let snapshot = excluded.isEmpty ? samples : samples.filter { !excluded.contains($0.key) }
        let file = CacheFile(root: root, name: Self.samplesFileName)
        if snapshot.isEmpty {
            result.removeFile(file)
        } else {
            do {
                let encoder = PropertyListEncoder()
                encoder.outputFormat = .binary
                try file.write(encoder.encode(snapshot))
            } catch {
                result.recordFailure(L("无法更新文件夹预览缓存（%@）", error.localizedDescription))
            }
        }
        return result
    }

    /// 移动、删除等已知写入后立即使本层失效。磁盘删除排在下一次磁盘读取之前。
    public func invalidateDirectory(_ directory: URL) {
        remove(path: directory.browsingPath)
    }

    @discardableResult
    public func removeSubtree(of directory: URL) -> Int {
        purgeSubtree(of: directory).count
    }

    @discardableResult
    public func purgeSubtree(of directory: URL) -> CacheMutationResult {
        queue.sync { purge(subtree: directory.browsingPath) }
    }

    @discardableResult
    public func removeAll() -> CacheMutationResult {
        queue.sync { purge() }
    }

    /// 仅在 queue 上调用。用缓存文件名去重，同一份清单在内存和磁盘各有一份时只计一次。
    private func purge(subtree: String? = nil, onDiskOnly: Bool = false) -> CacheMutationResult {
        func matches(_ path: String) -> Bool {
            guard let subtree else { return true }
            return path == subtree || path.hasPrefix(subtree == "/" ? "/" : subtree + "/")
        }

        var removed = Set<String>()
        var result = CacheMutationResult()
        if !onDiskOnly {
            if subtree != nil { loadSamplesOnQueue() }
            memoryLock.lock()
            if subtree == nil {
                samplesLoaded = true
                sampleFlushToken = nil
            }
            invalidationGeneration &+= 1
            pendingStores = pendingStores.filter { !matches($0.key) }
            for path in recency where matches(path) {
                removed.insert(Self.fileName(for: path))
                evictLocked(path)
            }
            let sampleCount = folderSamples.count
            for path in folderSamples.keys where matches(path) {
                folderSamples.removeValue(forKey: path)
                memoryOnlySamples.remove(path)
            }
            let updateSamples = subtree != nil && folderSamples.count != sampleCount
            memoryLock.unlock()
            if updateSamples { result = flushFolderSamplesToDisk() }
        }

        // 只认本缓存生成的文件名，清单头中的目录也必须与文件名相符。
        struct Header: Decodable { let directory: String }
        do {
            for name in try CacheFile.names(in: root) {
                let isIndex = Self.isIndex(name)
                guard isIndex || (subtree == nil && (name == Self.samplesFileName || Self.isTemporary(name))) else { continue }
                let file = CacheFile(root: root, name: name)
                guard let size = try? file.size() else {
                    result.recordFailure(L("部分目录清单无法读取，未能确定清理范围。"))
                    continue
                }
                if isIndex {
                    guard let data = try? file.read(),
                          let info = try? PropertyListDecoder().decode(Header.self, from: data),
                          Self.fileName(for: info.directory) == name else {
                        result.recordFailure(L("部分目录清单无法读取，未能确定清理范围。"))
                        continue
                    }
                    guard matches(info.directory) else { continue }
                }
                if result.removeFile(file) {
                    if isIndex { removed.insert(name) }
                    result.bytes += size
                }
            }
        } catch let error as POSIXError where error.code == .ENOENT {
            // 从未开启过落盘或目录已由系统清理。
        } catch {
            result.recordFailure(L("无法读取目录缓存（%@）", error.localizedDescription))
        }
        result.count = removed.count
        return result
    }

    public var entryCount: Int { queue.sync { indexFiles().count } }

    /// 拼贴采样也占磁盘，但不计入访问过的目录份数。
    public func allocatedBytes() -> Int64 {
        queue.sync {
            let sampleBytes = (try? CacheFile(root: root, name: Self.samplesFileName).size()) ?? 0
            return indexFiles().reduce(sampleBytes, +)
        }
    }

    private static func isIndex(_ name: String) -> Bool {
        name.hasSuffix(".plist") && CacheFile.isHash(String(name.dropLast(6)))
    }

    private func indexFiles() -> [Int64] {
        let files = (try? CacheFile.names(in: root)) ?? []
        return files.filter(Self.isIndex).compactMap { try? CacheFile(root: root, name: $0).size() }
    }

    private static func isTemporary(_ name: String) -> Bool {
        if CacheFile.isTemporary(name) { return true }
        // 兼容旧版 Data.write(.atomic) 遗留的临时文件。
        let parts = name.components(separatedBy: ".plist.sb-")
        return parts.count == 2 && CacheFile.isHash(parts[0]) && (4...12).contains(parts[1].count) &&
            parts[1].allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    private static func removeStrayTemporaries(in root: URL) {
        for name in (try? CacheFile.names(in: root)) ?? [] where isTemporary(name) {
            _ = try? CacheFile(root: root, name: name).remove()
        }
    }

    private static func isDirectChild(_ item: MediaItem, prefix: String) -> Bool {
        guard !item.name.isEmpty, !item.name.hasPrefix("."), !item.name.contains("/"), !item.name.contains("\0") else { return false }
        if prefix.hasPrefix("rawglance-ssh://") {
            guard let folder = URL(string: prefix), item.url.sshRelativePath != nil else { return false }
            return item.url == folder.appendingPathComponent(item.name, isDirectory: item.isDirectory) &&
                item.kind == SSHLibraryStore.kind(for: item.name, directory: item.isDirectory)
        }
        return item.url.isFileURL && item.url.path == prefix + item.name
    }

    // MARK: - Plumbing

    private func load(path: String) -> Entry? {
        memoryLock.lock()
        if let cached = cachedLocked(path) { memoryLock.unlock(); return cached }
        let shouldReadDisk = persistsToDisk
        let generation = invalidationGeneration
        memoryLock.unlock()
        guard shouldReadDisk else { return nil }
        return queue.sync {
            memoryLock.lock()
            if let cached = cachedLocked(path) { memoryLock.unlock(); return cached }
            memoryLock.unlock()
            guard diskPersistenceEnabled else { return nil }
            let file = CacheFile(root: root, name: Self.fileName(for: path))
            guard let data = try? file.read(),
                  let entry = try? PropertyListDecoder().decode(Entry.self, from: data),
                  entry.directory == path else { return nil }
            let prefix = path == "/" ? "/" : path + "/"
            guard entry.items.allSatisfy({ Self.isDirectChild($0, prefix: prefix) }) else { return nil }
            memoryLock.lock(); defer { memoryLock.unlock() }
            if let cached = cachedLocked(path) { return cached }
            guard generation == invalidationGeneration else { return nil }
            rememberLocked(entry)
            return entry
        }
    }

    private func remove(path: String, scannedAt: Date? = nil) {
        memoryLock.lock(); defer { memoryLock.unlock() }
        if let scannedAt, memory[path]?.scannedAt != scannedAt { return }
        invalidationGeneration &+= 1
        evictLocked(path)
        pendingStores[path] = nil
        let loadSamples = !samplesLoaded
        let removedSample = folderSamples.removeValue(forKey: path) != nil
        memoryOnlySamples.remove(path)
        queue.async { [self] in
            guard diskPersistenceEnabled else { return }
            for spelling in cachePathSpellings(path) {
                _ = try? CacheFile(root: root, name: Self.fileName(for: spelling)).remove()
            }
            var removedFromDisk = false
            if loadSamples {
                loadSamplesOnQueue()
                memoryLock.lock()
                removedFromDisk = folderSamples.removeValue(forKey: path) != nil
                memoryOnlySamples.remove(path)
                memoryLock.unlock()
            }
            if removedSample || removedFromDisk { flushFolderSamplesToDisk() }
        }
    }

    static func fileName(for path: String) -> String {
        var value: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in path.utf8 {
            value ^= UInt64(byte)
            value = value &* 0x0000_0100_0000_01b3
        }
        return String(value, radix: 16) + ".plist"
    }

    static func directoryModified(_ directory: URL) -> TimeInterval? {
        guard directory.isFileURL, let attributes = try? FileManager.default.attributesOfItem(atPath: directory.path),
              let date = attributes[.modificationDate] as? Date else { return nil }
        return date.timeIntervalSince1970
    }

    /// 抽查清单里前几个条目是否还是"老样子"。
    ///
    /// 目录 mtime 只管增删，不管"某个文件被原地替换"——相机回放、修图软件导出都可能在**不改
    /// 目录项**的情况下换掉一张图。所以再核对少量条目的大小与修改时间；只要有一个对不上就当整份
    /// 作废。抽样固定按名字排序取前几个，保证同一目录每次校验的是同一批文件。
    static func samplesStillMatch(_ items: [MediaItem], in directory: URL) -> Bool {
        // O(N) 挑出名字按字典序最小的前 8 个文件，避免对几万项做 O(N log N) 全量排序。
        var sample: [MediaItem] = []
        sample.reserveCapacity(8)
        for item in items where !item.isDirectory {
            if sample.count < 8 {
                let pos = sample.firstIndex { item.name < $0.name } ?? sample.endIndex
                sample.insert(item, at: pos)
            } else if let last = sample.last, item.name < last.name {
                let pos = sample.firstIndex { item.name < $0.name } ?? (sample.count - 1)
                sample.insert(item, at: pos)
                sample.removeLast()
            }
        }
        guard !sample.isEmpty else { return true }
        for item in sample {
            guard item.version.matches(ThumbnailCache.stamp(of: item.url)) else { return false }
        }
        return true
    }
}
