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
    }

    private static let samplesFileName = "folder_samples.bin"

    private let root: URL
    private let queue = DispatchQueue(label: "PhotoBrowser.directoryIndex", qos: .utility)
    private var memory: [String: Entry] = [:]
    private var folderSamples: [String: SampleEntry] = [:]
    private var samplesLoaded = false
    private var sampleFlushScheduled = false
    private let memoryLock = NSLock()
    private var persistsToDisk: Bool

    public private(set) var hits = 0
    public private(set) var misses = 0
    public private(set) var staleDrops = 0

    public init(root: URL? = nil, persistsToDisk: Bool? = nil) {
        let resolvedPersistence = persistsToDisk ?? (root == nil ? ThumbnailCache.isDiskPersistenceEnabled : true)
        self.root = root ?? DirectoryIndexCache.defaultRoot()
        self.persistsToDisk = resolvedPersistence
        if resolvedPersistence {
            try? FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
        }
    }

    /// 切换是否把目录清单落盘。关闭时保留当前会话内存里的清单（当次浏览来回进退仍 0ms），但立刻清除磁盘上的 `.plist` 文件且后续不再写盘。
    public func setDiskPersistenceEnabled(_ enabled: Bool) {
        memoryLock.lock()
        persistsToDisk = enabled
        memoryLock.unlock()
        if enabled {
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        } else {
            queue.sync {
                try? FileManager.default.removeItem(at: root)
            }
        }
    }

    public static func defaultRoot() -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let bundle = Bundle.main.bundleIdentifier ?? "io.github.dabi1226.RawGlance"
        return base.appendingPathComponent(bundle, isDirectory: true)
            .appendingPathComponent("DirectoryIndex", isDirectory: true)
    }

    public struct Snapshot {
        public let items: [MediaItem]
        public let volume: VolumeKind
        public let isFresh: Bool
    }

    public var cacheRoot: URL { root }

    /// 纯内存快照探测：零磁盘与网络 I/O，供导航入口决定能否瞬时铺出已知清单。
    public func memorySnapshot(for directory: URL) -> Snapshot? {
        let path = directory.standardizedFileURL.path
        memoryLock.lock()
        let entry = memory[path]
        memoryLock.unlock()
        guard let entry else { return nil }
        return Snapshot(items: entry.items, volume: entry.volume,
                        isFresh: Self.freshnessEnabled && Self.isFresh(entry, now: Date()))
    }

    /// 本机缓存快照（内存 + 本机 SSD plist）：绝不触碰目标挂载卷，供网络目录先上屏、后台再核实。
    public func localSnapshot(for directory: URL) -> Snapshot? {
        let path = directory.standardizedFileURL.path
        guard let entry = load(path: path) else { return nil }
        return Snapshot(items: entry.items, volume: entry.volume,
                        isFresh: Self.freshnessEnabled && Self.isFresh(entry, now: Date()))
    }

    /// 命中就返回清单，没命中（或验证不过）返回 nil。**阻塞**，只在扫描队列上调用。
    public func listing(for directory: URL, validate: Bool = true) -> [MediaItem]? {
        let path = directory.standardizedFileURL.path
        guard var entry = load(path: path) else { misses += 1; return nil }
        // 保鲜期（TTL）：**不花任何 I/O** 的闸门。
        if validate, Self.freshnessEnabled, Self.isFresh(entry, now: Date()) {
            hits += 1
            return entry.items
        }
        let liveVolume = VolumeKind.of(directory)
        guard entry.volume == liveVolume else {
            staleDrops += 1; remove(path: path); misses += 1; return nil
        }
        let live = Self.directoryModified(directory)
        guard let live, abs(live - entry.directoryModified) < 0.001 else {
            staleDrops += 1; remove(path: path); misses += 1; return nil
        }
        // 网络卷只做目录 mtime 单次校验，避免每次过保鲜期又串行发 8 次文件 stat 往返；
        // 本地/外置卷 stat 仅微秒级，继续保留前 8 个文件抽样以捕获原地改写。
        if validate, liveVolume != .network, !Self.samplesStillMatch(entry.items, in: directory) {
            staleDrops += 1; remove(path: path); misses += 1; return nil
        }
        entry.scannedAt = Date()
        memoryLock.lock(); memory[path] = entry; memoryLock.unlock()
        hits += 1
        return entry.items
    }

    /// 清单的保鲜期开关与窗口长度，设置页可改，存在 `UserDefaults` 里。
    public static let freshnessKey = "DirectoryIndexFreshnessSeconds"

    /// 0 表示关闭：每次进目录都验证。默认 30 秒。
    public static var freshness: TimeInterval {
        if UserDefaults.standard.object(forKey: freshnessKey) == nil { return 30 }
        return TimeInterval(UserDefaults.standard.integer(forKey: freshnessKey))
    }

    public static var freshnessEnabled: Bool { freshness > 0 }

    static func isFresh(_ entry: Entry, now: Date) -> Bool {
        let window = freshness
        guard window > 0 else { return false }
        return now.timeIntervalSince(entry.scannedAt) < window
    }

    /// 枚举完之后写一份。`directoryModified` 用枚举**之后**再取一次的值，避免把扫描期间的改动漏掉。
    public func store(_ items: [MediaItem], for directory: URL) {
        store(Self.prepareEntry(items, for: directory, volume: VolumeKind.of(directory)))
    }

    /// 在扫描队列取目录属性。等到扫描结果仍是当前目录时，再发布这份清单。
    public static func prepareEntry(_ items: [MediaItem], for directory: URL, volume: VolumeKind) -> Entry {
        Entry(directory: directory.standardizedFileURL.path, scannedAt: Date(), volume: volume,
              directoryModified: directoryModified(directory) ?? 0, items: items)
    }

    public func store(_ entry: Entry) {
        let path = entry.directory
        memoryLock.lock()
        memory[path] = entry
        let shouldPersist = persistsToDisk
        memoryLock.unlock()
        guard shouldPersist else { return }
        queue.async { [root] in
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let url = root.appendingPathComponent(Self.fileName(for: path))
            guard let data = try? PropertyListEncoder().encode(entry) else { return }
            try? data.write(to: url, options: .atomic)
            Self.removeStrayTemporaries(in: root)
        }
    }

    /// 复用本机已有的子目录图片采样（由父目录实时扫出的子目录 `directoryModified` 校验）：
    /// 命中时完全省去跨 SMB 打开子目录跑 `getattrlistbulk` 的网络往返；子目录一旦增删改名文件，`directoryModified` 变化即自动失效。
    public func cachedFolderSample(for directory: URL, directoryModified: TimeInterval) -> [MediaItem]? {
        guard directoryModified > 0 else { return nil }
        let path = directory.standardizedFileURL.path
        if let fullEntry = load(path: path),
           abs(fullEntry.directoryModified - directoryModified) < 0.001
            || (Self.freshnessEnabled && Self.isFresh(fullEntry, now: Date())) {
            let stills = fullEntry.items.filter { !$0.isDirectory && ($0.kind == .image || $0.kind == .raw) }
            let regular = stills.filter { $0.kind == .image }
            return regular.count >= 4 ? Array(regular.prefix(8)) : Array(stills.prefix(8))
        }
        memoryLock.lock()
        ensureSamplesLoadedLocked()
        let hit = folderSamples[path]
        memoryLock.unlock()
        guard let hit, abs(hit.directoryModified - directoryModified) < 0.001 else { return nil }
        return hit.items
    }

    public func storeFolderSample(_ items: [MediaItem], for directory: URL, directoryModified: TimeInterval) {
        guard directoryModified > 0 else { return }
        let path = directory.standardizedFileURL.path
        var shouldScheduleFlush = false
        memoryLock.lock()
        ensureSamplesLoadedLocked()
        folderSamples[path] = SampleEntry(directoryModified: directoryModified, items: items)
        if persistsToDisk, !sampleFlushScheduled {
            sampleFlushScheduled = true
            shouldScheduleFlush = true
        }
        memoryLock.unlock()
        guard shouldScheduleFlush else { return }
        queue.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.flushFolderSamplesToDisk()
        }
    }

    private func ensureSamplesLoadedLocked() {
        guard !samplesLoaded else { return }
        samplesLoaded = true
        guard persistsToDisk else { return }
        let url = root.appendingPathComponent(Self.samplesFileName)
        guard let data = try? Data(contentsOf: url),
              let decoded = try? PropertyListDecoder().decode([String: SampleEntry].self, from: data) else {
            return
        }
        for (k, v) in decoded where folderSamples[k] == nil {
            folderSamples[k] = v
        }
    }

    private func flushFolderSamplesToDisk() {
        memoryLock.lock()
        sampleFlushScheduled = false
        let shouldPersist = persistsToDisk
        let snapshot = folderSamples
        memoryLock.unlock()
        guard shouldPersist else { return }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent(Self.samplesFileName)
        if snapshot.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let data = try? encoder.encode(snapshot) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// 硬刷新用：把某棵目录树下的清单全部作废（含目录自身）。
    @discardableResult
    public func removeSubtree(of directory: URL) -> Int {
        let prefix = directory.standardizedFileURL.path
        var removed = 0
        var removedSamples = false
        memoryLock.lock()
        ensureSamplesLoadedLocked()
        for key in memory.keys where key == prefix || key.hasPrefix(prefix + "/") {
            memory.removeValue(forKey: key); removed += 1
        }
        for key in folderSamples.keys where key == prefix || key.hasPrefix(prefix + "/") {
            folderSamples.removeValue(forKey: key)
            removedSamples = true
        }
        let shouldPersist = persistsToDisk
        memoryLock.unlock()
        if removedSamples, shouldPersist {
            queue.async { [weak self] in self?.flushFolderSamplesToDisk() }
        }
        // 磁盘上的每一份都自带路径，读出来比对前缀即可——清单数量是"进过的目录数"，不是文件数。
        for file in Self.indexFiles(in: root) {
            guard file.pathExtension == "plist",
                  let data = try? Data(contentsOf: file),
                  let entry = try? PropertyListDecoder().decode(Entry.self, from: data) else { continue }
            let directoryPath = entry.directory
            if directoryPath == prefix || directoryPath.hasPrefix(prefix + "/") {
                try? FileManager.default.removeItem(at: file)
                removed += 1
            }
        }
        return removed
    }

    public func removeAll() {
        memoryLock.lock()
        memory.removeAll()
        folderSamples.removeAll()
        samplesLoaded = true
        sampleFlushScheduled = false
        let shouldRecreate = persistsToDisk
        memoryLock.unlock()
        try? FileManager.default.removeItem(at: root)
        if shouldRecreate {
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
    }

    public var entryCount: Int { Self.indexFiles(in: root).count }

    public func allocatedBytes() -> Int64 {
        Self.indexFiles(in: root, keys: [.fileSizeKey]).reduce(Int64(0)) { total, file in
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return total + Int64(size)
        }
    }

    /// 只认真正的清单文件。
    ///
    /// `.atomic` 写盘会在同一目录里先落一个 `.plist.sb-XXXX` 临时文件，进程被杀或写入被打断时会
    /// 留下它。那些残留既不是清单也不该被统计，顺手清掉，统计也只数 `.plist` 结尾的。
    private static func indexFiles(in root: URL, keys: [URLResourceKey] = []) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: root,
            includingPropertiesForKeys: keys)) ?? []
        return files.filter { $0.lastPathComponent.hasSuffix(".plist") }
    }

    static func removeStrayTemporaries(in root: URL) {
        let files = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent.contains(".plist.sb-") {
            try? FileManager.default.removeItem(at: file)
        }
    }

    // MARK: - Plumbing

    private func load(path: String) -> Entry? {
        memoryLock.lock()
        if let cached = memory[path] { memoryLock.unlock(); return cached }
        let shouldReadDisk = persistsToDisk
        memoryLock.unlock()
        guard shouldReadDisk else { return nil }
        let url = root.appendingPathComponent(Self.fileName(for: path))
        guard let data = try? Data(contentsOf: url),
              let entry = try? PropertyListDecoder().decode(Entry.self, from: data) else { return nil }
        memoryLock.lock(); memory[path] = entry; memoryLock.unlock()
        return entry
    }

    private func remove(path: String) {
        memoryLock.lock(); memory.removeValue(forKey: path); memoryLock.unlock()
        try? FileManager.default.removeItem(at: root.appendingPathComponent(Self.fileName(for: path)))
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
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: directory.path),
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
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: item.url.path) else {
                // 文件没了：目录 mtime 本该变，这里再兜一层。
                return false
            }
            let size = (attributes[.size] as? NSNumber)?.int64Value ?? -1
            let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? -1
            if size != item.size || abs(modified - item.modifiedInterval) > 0.001 { return false }
        }
        return true
    }
}
