import Foundation

/// All mutable scheduling state and cache access are confined to the main thread.
/// Worker queues only decode immutable requests and return results to the main queue.
public final class PreviewPipeline {
    public var onReady: ((Int, DecodedPreview) -> Void)?
    /// The current listing already wanted this neighbour. Observers may borrow
    /// its pixels without changing demand, the foreground target or hit counts.
    public var onPrefetchReady: ((Int, DecodedPreview) -> Void)?
    public var onFailure: ((Int, String) -> Void)?
    public private(set) var cacheHits = 0
    public private(set) var cacheMisses = 0
    public let memoryBudget: Int

    private struct Key: Hashable {
        let generation: Int
        let index: Int
        let pixels: Int
    }

    /// 工作任务按代数和下标取消，已解码的帧则按文件版本与像素尺寸复用。
    /// 同目录删片、重排和筛选只会改变下标，不应使下一张预读失效。
    private enum Listing {
        case files([URL])
        case items([MediaItem])

        var count: Int {
            switch self {
            case .files(let urls): return urls.count
            case .items(let items): return items.count
            }
        }

        func url(at index: Int) -> URL {
            switch self {
            case .files(let urls): return urls[index]
            case .items(let items): return items[index].url
            }
        }

        func cacheKey(_ key: Key) -> NSString {
            if case .items(let items) = self {
                let item = items[key.index]
                // 无修改时间又无稳定标识时，不能把旧批次视为同一份原件。
                if item.fileID != 0 || item.modifiedInterval > 0 {
                    let birth = item.created.timeIntervalSinceReferenceDate.bitPattern
                    return "\(key.pixels)|\(item.version.cacheKey)|\(birth)|\(item.url.absoluteString)" as NSString
                }
            }
            return "\(key.generation):\(key.index):\(key.pixels)" as NSString
        }
    }
    private let cache = NSCache<NSString, DecodedPreview>()
    private let decode: (URL, Int) throws -> DecodedPreview
    private let foreground = DispatchQueue(label: "PhotoBrowser.current", qos: .userInitiated, attributes: .concurrent)
    private let prefetch = DispatchQueue(label: "PhotoBrowser.prefetch", qos: .utility, attributes: .concurrent)
    private var listing = Listing.files([])
    private var displayable: IndexSet?
    private var generation = 0
    private var target: Key?
    private var desired: [Key] = []
    private var inFlight = Set<Key>()
    private var failures: [Key: String] = [:]
    private var foregroundCount = 0
    private var foregroundKeys = Set<Key>()
    private var backgroundCount = 0
    private var pumpScheduled = false
    private var pressure: MemoryPressureLevel = .normal
    private var prefetched = Set<Key>()
    // Pin only the displayed target against NSCache eviction.
    private var currentPreview: (Key, DecodedPreview)?

    public init(memoryBudget: Int? = nil,
                decode: @escaping (URL, Int) throws -> DecodedPreview = {
                    try PreviewDecoder.decode(url: $0, maxPixelSize: $1)
                }) {
        self.decode = decode
        self.memoryBudget = memoryBudget ?? Int(min(192 * 1024 * 1024, max(64 * 1024 * 1024,
            ProcessInfo.processInfo.physicalMemory / 16)))
        cache.totalCostLimit = self.memoryBudget
    }

    public func setMemoryPressure(_ level: MemoryPressureLevel) {
        precondition(Thread.isMainThread)
        guard pressure != level else { return }
        pressure = level
        if !level.allowsPrefetch {
            prefetched.removeAll()
            // currentPreview keeps the displayed frame alive.
            cache.removeAllObjects()
        }
        schedulePump()
    }

    public func reset(files: [URL], displayable: IndexSet? = nil) {
        reset(.files(files), displayable: displayable, keepingFrames: false)
    }

    public func reset(items: [MediaItem], displayable: IndexSet) {
        precondition(Thread.isMainThread)
        let sameFolder: Bool
        if case .items(let previous) = listing, let old = previous.first, let new = items.first {
            sameFolder = old.url.deletingLastPathComponent() == new.url.deletingLastPathComponent()
        } else { sameFolder = false }
        reset(.items(items), displayable: displayable, keepingFrames: sameFolder)
    }

    private func reset(_ source: Listing, displayable: IndexSet?, keepingFrames: Bool) {
        precondition(Thread.isMainThread)
        generation += 1
        prefetched.removeAll()
        listing = source
        self.displayable = displayable
        target = nil
        desired = []
        failures.removeAll()
        currentPreview = nil
        if !keepingFrames { cache.removeAllObjects() }
        cacheHits = 0
        cacheMisses = 0
        // Already-running filesystem calls cannot safely be interrupted. Old results are discarded.
    }

    /// Never performs filesystem access. A cache hit is returned synchronously.
    public func select(index: Int, pixels: Int, direction: Int, prefetchNeighbors: Bool = true) -> DecodedPreview? {
        precondition(Thread.isMainThread)
        guard (0..<listing.count).contains(index), pixels > 0 else { return nil }
        let key = Key(generation: generation, index: index, pixels: pixels)
        if target != key { prefetched.removeAll(keepingCapacity: true) }
        target = key
        desired = [key]
        if prefetchNeighbors, pixels <= 4096 {
            let capacity = max(3, min(25, memoryBudget / (pixels * pixels * 4)))
            let rows = PhotoLibrary.neighbors(index: index, count: listing.count, direction: direction,
                ahead: min(2, capacity - 2), behind: 1, displayable: displayable)
            // 视频仍占一个翻页位置，但不启动播放器，不把视频路径交给图片解码器。
            for row in rows.dropFirst() {
                let kind = MediaKind(extension: listing.url(at: row).pathExtension)
                if kind == .image || kind == .raw {
                    desired.append(Key(generation: generation, index: row, pixels: pixels))
                }
            }
        }
        // Returning to fit must restore normal neighbour demand without
        // rereading a sharper frame or swapping it for a less detailed one.
        if let preview = heldPreview(for: key) {
            cacheHits += 1
            schedulePump()
            return preview
        }
        let result = cache.object(forKey: listing.cacheKey(key))
        if let result {
            currentPreview = (key, result)
            cacheHits += 1
        } else {
            cacheMisses += 1
        }
        schedulePump()
        return result
    }

    public func suspend(keepingVersionedFrames: Bool = false) {
        precondition(Thread.isMainThread)
        // Reopening a photo after a transient NAS error should allow a new read.
        // A previous in-flight attempt must not repopulate the failure cache.
        generation += 1
        failures.removeAll()
        target = nil; desired = []; currentPreview = nil; prefetched.removeAll()
        // A movie between two stills stops outstanding reads but should not
        // discard a warm image. Unversioned keys cannot cross the generation.
        if !keepingVersionedFrames || !pressure.allowsPrefetch { cache.removeAllObjects() }
    }

    public func failure(index: Int, pixels: Int) -> String? {
        failures[Key(generation: generation, index: index, pixels: pixels)]
    }

    /// Does not change selection or access the filesystem; lets thumbnails reuse existing pixels.
    public func cachedPreview(index: Int, pixels: Int? = nil) -> DecodedPreview? {
        precondition(Thread.isMainThread)
        guard let edge = pixels ?? target?.pixels, edge > 0, (0..<listing.count).contains(index) else { return nil }
        let key = Key(generation: generation, index: index, pixels: edge)
        return heldPreview(for: key) ?? cache.object(forKey: listing.cacheKey(key))
    }

    private func heldPreview(for key: Key) -> DecodedPreview? {
        guard let (held, preview) = currentPreview, held.generation == key.generation,
              held.index == key.index, held.pixels >= key.pixels else { return nil }
        return preview
    }

    private func schedulePump() {
        guard !pumpScheduled else { return }
        pumpScheduled = true
        // Coalesce rapid key events; no unbounded FIFO of obsolete image requests.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pumpScheduled = false
            self.pump()
        }
    }

    private func needsDecode(_ key: Key) -> Bool {
        !inFlight.contains(key) && failures[key] == nil &&
        heldPreview(for: key) == nil && cache.object(forKey: listing.cacheKey(key)) == nil
    }

    private func pump() {
        let limit = pressure.concurrentJobs(foregroundKeys.contains(where: { $0 != target }) ? 2 : 1)
        if let target, foregroundCount < limit, needsDecode(target) { start(target, isForeground: true) }
        guard pressure.allowsPrefetch else { return }
        for key in desired where key != target && !prefetched.contains(key) {
            guard backgroundCount < 1 else { break }
            if needsDecode(key) {
                prefetched.insert(key)
                start(key, isForeground: false)
            }
        }
    }

    private func start(_ key: Key, isForeground: Bool) {
        let url = listing.url(at: key.index)
        let decode = self.decode
        inFlight.insert(key)
        if isForeground { foregroundCount += 1; foregroundKeys.insert(key) } else { backgroundCount += 1 }
        (isForeground ? foreground : prefetch).async { [weak self] in
            let result = Result { try decode(url, key.pixels) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.inFlight.remove(key)
                if isForeground { self.foregroundCount -= 1; self.foregroundKeys.remove(key) } else { self.backgroundCount -= 1 }
                if key.generation == self.generation, self.desired.contains(key),
                   self.target == key || self.pressure.allowsPrefetch {
                    switch result {
                    case .success(let preview):
                        if self.pressure.allowsPrefetch {
                            self.cache.setObject(preview, forKey: self.listing.cacheKey(key), cost: preview.cost)
                        }
                        if self.target == key {
                            self.currentPreview = (key, preview)
                            self.onReady?(key.index, preview)
                        } else {
                            self.onPrefetchReady?(key.index, preview)
                        }
                    case .failure(let error):
                        // 预读时的临时错误不能让用户实际翻到该照片时跳过前台读取。
                        if isForeground, self.target == key {
                            self.failures[key] = error.localizedDescription
                            self.onFailure?(key.index, error.localizedDescription)
                        } else {
                            self.prefetched.insert(key)
                        }
                    }
                }
                self.schedulePump()
            }
        }
    }
}
