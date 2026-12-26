import Foundation

/// All mutable scheduling state and cache access are confined to the main thread.
/// Worker queues only decode immutable requests and return results to the main queue.
public final class PreviewPipeline {
    public var onReady: ((Int, DecodedPreview) -> Void)?
    public var onFailure: ((Int, String) -> Void)?
    public private(set) var cacheHits = 0
    public private(set) var cacheMisses = 0
    public let memoryBudget: Int

    private struct Key: Hashable {
        let generation: Int
        let index: Int
        let pixels: Int
        var cacheKey: NSString { "\(generation):\(index):\(pixels)" as NSString }
    }
    private let cache = NSCache<NSString, DecodedPreview>()
    private let decode: (URL, Int) throws -> DecodedPreview
    private let foreground = DispatchQueue(label: "PhotoBrowser.current", qos: .userInitiated, attributes: .concurrent)
    private let prefetch = DispatchQueue(label: "PhotoBrowser.prefetch", qos: .utility, attributes: .concurrent)
    private var files: [URL] = []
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

    public func reset(files: [URL]) {
        precondition(Thread.isMainThread)
        generation += 1
        prefetched.removeAll()
        self.files = files
        target = nil
        desired = []
        failures.removeAll()
        currentPreview = nil
        cache.removeAllObjects()
        cacheHits = 0
        cacheMisses = 0
        // Already-running filesystem calls cannot safely be interrupted. Old results are discarded.
    }

    /// Never performs filesystem access. A cache hit is returned synchronously.
    public func select(index: Int, pixels: Int, direction: Int) -> DecodedPreview? {
        precondition(Thread.isMainThread)
        guard files.indices.contains(index) else { return nil }
        let key = Key(generation: generation, index: index, pixels: pixels)
        if target != key { prefetched.removeAll(keepingCapacity: true) }
        target = key
        let capacity = max(3, min(25, memoryBudget / max(1, pixels * pixels * 4)))
        let behind = min(4, max(1, (capacity - 1) / 3))
        desired = PhotoLibrary.neighbors(index: index, count: files.count, direction: direction,
            ahead: min(2, capacity - 1 - behind), behind: min(1, behind)).filter {
                $0 == index || (pixels <= 4096 && [MediaKind.image, .raw].contains(MediaKind(extension: files[$0].pathExtension)))
            }.map {
                Key(generation: generation, index: $0, pixels: pixels)
            }
        let result = currentPreview?.0 == key ? currentPreview?.1 : cache.object(forKey: key.cacheKey)
        if let result {
            currentPreview = (key, result)
            cacheHits += 1
        } else {
            cacheMisses += 1
        }
        schedulePump()
        return result
    }

    public func suspend() {
        target = nil; desired = []; currentPreview = nil; cache.removeAllObjects(); prefetched.removeAll()
    }

    public func failure(index: Int, pixels: Int) -> String? {
        failures[Key(generation: generation, index: index, pixels: pixels)]
    }

    /// Does not change selection or access the filesystem; lets thumbnails reuse existing pixels.
    public func cachedPreview(index: Int) -> DecodedPreview? {
        precondition(Thread.isMainThread)
        guard let target else { return nil }
        let key = Key(generation: generation, index: index, pixels: target.pixels)
        return currentPreview?.0 == key ? currentPreview?.1 : cache.object(forKey: key.cacheKey)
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
        currentPreview?.0 != key && cache.object(forKey: key.cacheKey) == nil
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
        let url = files[key.index]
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
                            self.cache.setObject(preview, forKey: key.cacheKey, cost: preview.cost)
                        }
                        if self.target == key {
                            self.currentPreview = (key, preview)
                            self.onReady?(key.index, preview)
                        }
                    case .failure(let error):
                        self.failures[key] = error.localizedDescription
                        if self.target == key { self.onFailure?(key.index, error.localizedDescription) }
                    }
                }
                self.schedulePump()
            }
        }
    }
}
