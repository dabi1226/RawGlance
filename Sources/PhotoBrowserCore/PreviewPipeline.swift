import Foundation

/// All mutable scheduling state and cache access are confined to the main thread.
/// Worker queues only decode immutable requests and return results to the main queue.
public final class PreviewPipeline {
    public var onReady: ((Int, DecodedPreview) -> Void)?
    /// The current listing already wanted this neighbour. Observers may borrow
    /// its pixels without changing demand, the foreground target or hit counts.
    public var onPrefetchReady: ((Int, DecodedPreview) -> Void)?
    public var onFailure: ((Int, String) -> Void)?
    public var onNetworkReadFailure: ((URL, Error) -> Void)?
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
    private let decode: ((URL, Int) throws -> DecodedPreview)?
    // Only the reader's cancellation bit crosses queues. Never hold the lock during SMB I/O.
    private final class ReadPermit {
        private let lock = NSLock()
        private var cancelled = false
        var active: Bool { lock.withLock { !cancelled } }
        func cancel() { lock.withLock { cancelled = true } }
    }
    private var reads: [Key: ReadPermit] = [:]
    private var networkReads = Set<Key>()
    private var network = false
    private var allowNetworkPrefetch = false
    var decodeNetwork: (URL, Int, @escaping () -> Bool) throws -> DecodedPreview = PreviewDecoder.decodeNetwork
    private let foreground = DispatchQueue(label: "PhotoBrowser.current", qos: .userInitiated, attributes: .concurrent)
    private let prefetch = DispatchQueue(label: "PhotoBrowser.prefetch", qos: .utility, attributes: .concurrent)
    private var listing = Listing.files([])
    private var displayable: IndexSet?
    private var generation = 0
    private var target: Key?
    private var incoming: Key?
    private var desired: [Key] = []
    private var inFlight = Set<Key>()
    private var failures: [Key: String] = [:]
    private var foregroundKeys = Set<Key>()
    private var backgroundCount = 0
    private var pumpScheduled = false
    private var pressure: MemoryPressureLevel = .normal
    private var prefetched = Set<Key>()
    // Pin only the displayed target against NSCache eviction.
    private var currentPreview: (Key, DecodedPreview)?

    public init(memoryBudget: Int? = nil,
                decode: ((URL, Int) throws -> DecodedPreview)? = nil) {
        self.decode = decode
        self.memoryBudget = memoryBudget ?? Int(min(192 * 1024 * 1024, max(64 * 1024 * 1024,
            ProcessInfo.processInfo.physicalMemory / 16)))
        cache.totalCostLimit = self.memoryBudget
    }

    deinit { cancelReads() }

    public func setMemoryPressure(_ level: MemoryPressureLevel) {
        precondition(Thread.isMainThread)
        guard pressure != level else { return }
        pressure = level
        if !level.allowsPrefetch {
            cancelReads(except: target)
            incoming = nil
            prefetched.removeAll()
            // currentPreview keeps the displayed frame alive.
            cache.removeAllObjects()
        }
        schedulePump()
    }

    public func reset(files: [URL], displayable: IndexSet? = nil) {
        reset(.files(files), displayable: displayable, keepingFrames: false)
    }

    public func reset(items: [MediaItem], displayable: IndexSet, volume: VolumeKind = .unknown) {
        precondition(Thread.isMainThread)
        let sameFolder: Bool
        if case .items(let previous) = listing, let old = previous.first, let new = items.first {
            sameFolder = old.url.deletingLastPathComponent() == new.url.deletingLastPathComponent()
        } else { sameFolder = false }
        reset(.items(items), displayable: displayable, keepingFrames: sameFolder)
        network = volume == .network
    }

    private func cancelReads(except keep: Key? = nil) {
        for (key, permit) in reads where key != keep { permit.cancel() }
    }

    private func reset(_ source: Listing, displayable: IndexSet?, keepingFrames: Bool) {
        precondition(Thread.isMainThread)
        cancelReads()
        network = false
        allowNetworkPrefetch = false
        generation += 1
        prefetched.removeAll()
        listing = source
        self.displayable = displayable
        target = nil
        incoming = nil
        desired = []
        failures.removeAll()
        currentPreview = nil
        if !keepingFrames { cache.removeAllObjects() }
        cacheHits = 0
        cacheMisses = 0
        // Already-running filesystem calls cannot safely be interrupted. Old results are discarded.
    }

    /// At 5K/6K a single decoded frame can cost 96 MB. Warm a smaller local
    /// frame, or one full-sized network neighbour if it fits, so an SMB RAW
    /// does not have to cross the network twice.
    private func neighborKey(_ key: Key) -> Key {
        guard key.pixels > 4096 else { return key }
        if network, memoryBudget >= 2 * MediaLimits.previewPixels * 4 { return key }
        let allowance = min(3072, Int(sqrt(Double(max(1, memoryBudget)) / 16)))
        return Key(generation: key.generation, index: key.index, pixels: max(512, allowance / 256 * 256))
    }

    private func pinWarmFrame(_ frame: DecodedPreview, warm: Key, target: Key) {
        // The decoded sensor/overview can be smaller than even the warm request.
        // Only promote a frame when a second read cannot add resolution.
        let complete = frame.sourcePixelSize == CGSize(width: frame.image.width, height: frame.image.height)
            || (frame.detail != nil && max(frame.image.width, frame.image.height) < warm.pixels)
        currentPreview = (complete ? target : warm, frame)
    }

    /// Never performs filesystem access. A cache hit is returned synchronously.
    public func select(index: Int, pixels: Int, direction: Int, prefetchNeighbors: Bool = true) -> DecodedPreview? {
        precondition(Thread.isMainThread)
        guard (0..<listing.count).contains(index), pixels > 0 else { return nil }
        let pixels = min(MediaLimits.stripSide, pixels)
        let key = Key(generation: generation, index: index, pixels: pixels)
        let warm = prefetchNeighbors ? neighborKey(key) : key
        incoming = warm != key && inFlight.contains(warm) ? warm : nil
        if target != key {
            for (old, permit) in reads where old != key && old != incoming { permit.cancel() }
            prefetched.removeAll(keepingCapacity: true)
        }
        target = key
        desired = [key]
        if prefetchNeighbors {
            let capacity = max(3, min(25, memoryBudget / (pixels * pixels * 4)))
            let large = pixels > 4096
            let one = network || (large && memoryBudget < 128 * 1024 * 1024)
            let rows = PhotoLibrary.neighbors(index: index, count: listing.count, direction: direction,
                ahead: one || large ? 1 : min(2, capacity - 2), behind: 1, displayable: displayable)
            // 视频仍占一个翻页位置，但不启动播放器，不把视频路径交给图片解码器。
            for row in rows.dropFirst() {
                let kind = MediaKind(extension: listing.url(at: row).pathExtension)
                if kind == .image || kind == .raw {
                    desired.append(Key(generation: generation, index: row, pixels: warm.pixels))
                    if one { break }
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
        var result = cache.object(forKey: listing.cacheKey(key))
        if let result {
            currentPreview = (key, result)
            cacheHits += 1
        } else if warm != key, let frame = heldPreview(for: warm) ?? cache.object(forKey: listing.cacheKey(warm)) {
            pinWarmFrame(frame, warm: warm, target: key)
            result = frame
            cacheHits += 1
        } else {
            if currentPreview?.0.index != key.index { currentPreview = nil }
            cacheMisses += 1
        }
        schedulePump()
        return result
    }

    public func suspend(keepingVersionedFrames: Bool = false) {
        precondition(Thread.isMainThread)
        cancelReads()
        // Reopening a photo after a transient NAS error should allow a new read.
        // A previous in-flight attempt must not repopulate the failure cache.
        generation += 1
        failures.removeAll()
        target = nil; incoming = nil; desired = []; currentPreview = nil; prefetched.removeAll()
        // Unversioned keys cannot cross the generation.
        if !keepingVersionedFrames || !pressure.allowsPrefetch { cache.removeAllObjects() }
    }

    public func failure(index: Int, pixels: Int) -> String? {
        failures[Key(generation: generation, index: index, pixels: pixels)]
    }

    public func retryNetworkFailures(_ urls: Set<URL>) {
        precondition(Thread.isMainThread)
        guard network, !failures.isEmpty else { return }
        failures = failures.filter { !urls.contains(listing.url(at: $0.key.index)) }
        schedulePump()
    }

    /// Does not change selection or access the filesystem; lets thumbnails reuse existing pixels.
    public func cachedPreview(index: Int, pixels: Int? = nil) -> DecodedPreview? {
        precondition(Thread.isMainThread)
        guard let edge = pixels ?? target?.pixels, edge > 0, (0..<listing.count).contains(index) else { return nil }
        let key = Key(generation: generation, index: index, pixels: min(MediaLimits.stripSide, edge))
        if let full = heldPreview(for: key) ?? cache.object(forKey: listing.cacheKey(key)) { return full }
        let warm = neighborKey(key)
        guard warm != key else { return nil }
        return heldPreview(for: warm) ?? cache.object(forKey: listing.cacheKey(warm))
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
        // Two reads may both be inside the SMB client during an outage. They
        // must not occupy the foreground slots of a newly opened local folder.
        let busy = network ? foregroundKeys.count : foregroundKeys.filter { !networkReads.contains($0) }.count
        if let target, incoming == nil, busy < limit, needsDecode(target) { start(target, isForeground: true) }
        guard pressure.allowsPrefetch else { return }
        // Do not open a second full RAW while the first is still crossing the network.
        if network {
            guard allowNetworkPrefetch, let target, heldPreview(for: target) != nil else { return }
        }
        // Large originals share one isolated decode slot. Let the current
        // frame acquire it before a speculative neighbour can race ahead.
        if let target, target.pixels > 4096, inFlight.contains(target) || incoming != nil { return }
        for key in desired where key != target && !prefetched.contains(key) {
            guard backgroundCount < 1 else { break }
            if let target, key.pixels < target.pixels {
                let full = Key(generation: generation, index: key.index, pixels: target.pixels)
                if inFlight.contains(full) || cache.object(forKey: listing.cacheKey(full)) != nil { continue }
            }
            if needsDecode(key) {
                prefetched.insert(key)
                start(key, isForeground: false)
            }
        }
    }

    private func start(_ key: Key, isForeground: Bool) {
        let url = listing.url(at: key.index)
        let decode = self.decode
        let networkDecoder = decodeNetwork
        let permit = ReadPermit()
        reads[key] = permit
        let remote = network
        if remote { networkReads.insert(key) }
        let item: MediaItem?
        if case .items(let items) = listing { item = items[key.index] }
        else { item = nil }
        let stamp = item?.version
        inFlight.insert(key)
        if isForeground { foregroundKeys.insert(key) } else { backgroundCount += 1 }
        (isForeground ? foreground : prefetch).async { [weak self] in
            let start = ProcessInfo.processInfo.systemUptime
            let result: Result<DecodedPreview, Error> = ImageDecodeWorker.request(visible: isForeground) {
                guard permit.active else { throw CancellationError() }
                let frame: DecodedPreview
                if url.isSSHLibrary {
                    guard let item, let stamp else { throw SSHLibraryError.removed }
                    // Large tiled DNGs can exceed the full-file budget. Keep their
                    // overview and subsequent detail patches on range reads.
                    if item.kind == .raw, item.size > ThumbnailDecoder.maximumBufferedSourceBytes,
                       let large = try PreviewDecoder.largeRawPreview(url: url, maxPixelSize: key.pixels, network: true,
                                                                     remote: item, shouldContinue: { permit.active }) {
                        return large
                    }
                    return try SSHLibraryStore.shared.withOriginal(url, version: stamp, needed: { permit.active }) { local in
                        try networkDecoder(local, key.pixels) { permit.active }
                    }
                } else if remote { frame = try networkDecoder(url, key.pixels) { permit.active } }
                else if let decode { return try decode(url, key.pixels) }
                else { frame = try PreviewDecoder.load(url: url, edge: key.pixels, network: false) { permit.active } }
                guard permit.active else { throw CancellationError() }
                if let stamp, !stamp.matches(ThumbnailCache.stamp(of: url)) { throw CocoaError(.fileReadUnknown) }
                return frame
            }
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            DispatchQueue.main.async {
                guard let self else { return }
                self.reads[key] = nil
                self.networkReads.remove(key)
                self.inFlight.remove(key)
                if isForeground { self.foregroundKeys.remove(key) } else { self.backgroundCount -= 1 }
                let arriving = self.incoming == key
                if arriving { self.incoming = nil }
                if permit.active, key.generation == self.generation, self.desired.contains(key) || arriving,
                   self.target == key || arriving || self.pressure.allowsPrefetch {
                    switch result {
                    case .success(let preview):
                        // Slow links get only the requested photo. Re-evaluate after each
                        // actual read, not after a cache hit or on every input event.
                        if remote { self.allowNetworkPrefetch = elapsed < 1 }
                        if self.pressure.allowsPrefetch {
                            self.cache.setObject(preview, forKey: self.listing.cacheKey(key), cost: preview.cost)
                        }
                        if arriving, let target = self.target, self.heldPreview(for: target) == nil {
                            self.pinWarmFrame(preview, warm: key, target: target)
                            self.onReady?(key.index, preview)
                        } else if self.target == key {
                            self.currentPreview = (key, preview)
                            self.onReady?(key.index, preview)
                        } else {
                            self.onPrefetchReady?(key.index, preview)
                        }
                    case .failure(let error):
                        // 预读时的临时错误不能让用户实际翻到该照片时跳过前台读取。
                        if isForeground, self.target == key {
                            self.failures[key] = error.localizedDescription
                            if remote { self.onNetworkReadFailure?(url, error) }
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
