import Foundation

/// The order a view should ask for pictures in: everything on screen first, then the margin.
///
/// The pipeline decodes `wanted` in the order it is given, so this array *is* the priority. Handing
/// it one continuous range — visible plus a margin on both sides — put the off-screen margin ahead
/// of the first tile the user was actually looking at: measured in a 2500-photo folder, scrolling
/// to the middle asked for index 135 first while the topmost visible tile was 141, which is exactly
/// the "it started loading from 45% when I was at 50%" the user reported.
///
/// Duplicates are dropped, and the visible part is left in its own reading order — for a staggered
/// wall that is the order the tiles were laid out in, and for a grid it is row by row.
public func visibleFirstOrder(visible: [Int], lower: Int, upper: Int) -> [Int] {
    guard lower <= upper else { return visible }
    var seen = Set<Int>()
    var ordered: [Int] = []
    ordered.reserveCapacity(visible.count + (upper - lower + 1))
    for index in visible where seen.insert(index).inserted { ordered.append(index) }
    for index in lower...upper where seen.insert(index).inserted { ordered.append(index) }
    return ordered
}

/// 设置中的数值始终是共享、照片墙、列表三个缩略图池的总预算，启动和运行时使用同一分配方法。
public struct ThumbnailMemoryBudget: Equatable, Sendable {
    public static let choicesGiB: [Double] = [0.5] + (1...16).map { Double($0) }
    public let totalGiB: Double
    public init(totalGiB: Double) {
        self.totalGiB = Self.choicesGiB.last { $0 <= totalGiB } ?? 0.5
    }

    /// Volatile by design: a temporary warning must never change the user's saved preference.
    public static func dynamic(physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory,
                               pressure: MemoryPressureLevel = .normal) -> Self {
        let gib: UInt64 = 1_073_741_824
        let base = Self(totalGiB: physicalMemory <= 8 * gib ? 1 : Double(physicalMemory / 4 / gib))
        switch pressure {
        case .normal: return base
        case .warning: return Self(totalGiB: base.totalGiB / 2)
        case .critical: return Self(totalGiB: 0.5)
        }
    }

    public var totalBytes: Int { Int(totalGiB * 1_073_741_824) }
    public var sharedBytes: Int { totalBytes * 5 / 8 }
    public var gridBytes: Int { totalBytes * 5 / 16 }
    public var listBytes: Int { totalBytes / 16 }
}

/// Shared decoded pixels survive directory/viewport changes. NSCache charges bitmap bytes,
/// and OS memory pressure drops this expendable layer without affecting originals or disk cache.
public final class ThumbnailMemoryStore {
    public static let shared = ThumbnailMemoryStore()
    private final class Entry {
        let preview: DecodedPreview; let edge: Int
        init(_ preview: DecodedPreview, edge: Int) { self.preview = preview; self.edge = edge }
    }
    private let cache = NSCache<NSString, Entry>()
    private let storeLock = NSLock()
    /// Configured limit of the shared pool, separate from its actual occupancy.
    public private(set) var budget: Int

    /// 无键表示动态模式。手动档沿用旧版整 GiB 偏好，512 MiB 精确存为 0.5。
    public static let memoryBudgetKey = "ThumbnailMemoryBudgetGiB"

    public static func manualMemoryGiB(defaults: UserDefaults) -> Double? {
        let saved = defaults.double(forKey: memoryBudgetKey)
        guard saved.isFinite, saved > 0 else { return nil }
        return ThumbnailMemoryBudget(totalGiB: saved).totalGiB
    }

    public static func memoryBudget(defaults: UserDefaults,
                                    physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory,
                                    pressure: MemoryPressureLevel = .normal) -> ThumbnailMemoryBudget {
        if let manual = manualMemoryGiB(defaults: defaults) { return ThumbnailMemoryBudget(totalGiB: manual) }
        return .dynamic(physicalMemory: physicalMemory, pressure: pressure)
    }
    public static var preferredMemoryBudget: ThumbnailMemoryBudget { memoryBudget(defaults: .standard) }
    public static var preferredTotalGiB: Double { preferredMemoryBudget.totalGiB }
    public static var preferredBudget: Int { preferredMemoryBudget.sharedBytes }

    public init(budget: Int? = nil) {
        let budget = budget ?? ThumbnailMemoryStore.preferredBudget
        self.budget = budget; cache.totalCostLimit = budget
    }

    public func setBudget(_ value: Int) {
        storeLock.lock()
        defer { storeLock.unlock() }
        let limit = max(1, value)
        guard budget != limit else { return }
        if limit < budget { cache.removeAllObjects() }
        budget = limit
        cache.totalCostLimit = limit
    }

    public func removeAll() { cache.removeAllObjects() }
    private func key(_ url: URL, _ version: MediaVersion) -> NSString {
        "\(url.standardizedFileURL.path)|\(version.cacheKey)" as NSString
    }
    public func preview(url: URL, version: MediaVersion, edge: Int) -> DecodedPreview? {
        guard let entry = cache.object(forKey: key(url, version)), entry.edge >= edge else { return nil }
        return entry.preview
    }
    public func store(_ preview: DecodedPreview, url: URL, version: MediaVersion, edge: Int) {
        guard !preview.isQuick else { return }
        let key = key(url, version)
        storeLock.lock(); defer { storeLock.unlock() }
        if let existing = cache.object(forKey: key), existing.edge >= edge { return }
        cache.setObject(Entry(preview, edge: edge), forKey: key, cost: preview.cost)
    }
}

/// Latest-demand scheduler. Two regular jobs and one reserved slot for a new viewport.
/// File attributes, cache reads and geometry probes never run on the main thread.
public final class ThumbnailPipeline {
    public var onReady: ((Int) -> Void)?
    public var onThumbnail: ((Int, ThumbnailResult) -> Void)?
    public var sourcePreview: ((Int) -> DecodedPreview?)?
    public var diskCache: ThumbnailCache?
    /// 列表仅缓存摘要。其余管线默认和图片使用同一个缓存实例。
    public var metadataCache: ThumbnailCache?
    public private(set) var readBudget: Int
    public var targetPixelSize = 0
    public var maxConcurrentJobs = 2
    public var requestedPixelSize: ((Int) -> Int)?
    public var maxPixelSize: Int {
        didSet {
            guard oldValue != maxPixelSize else { return }
            failed.removeAll()
            prefetchJob = nil
            synchronizeDemand()
            pump()
        }
    }
    private struct SourceVersionChanged: Error {}
    private struct Job: Hashable {
        let generation: Int
        let index: Int
        let edge: Int
        let quickOnly: Bool
    }
    private let cache = NSCache<NSNumber, DecodedPreview>()
    private var renderedEdges: [Int: Int] = [:]
    private let worker = DispatchQueue(label: "PhotoBrowser.thumbnails", qos: .userInitiated, attributes: .concurrent)
    private let decode: (URL, Int) throws -> DecodedPreview
    private let boundedDecode: ((URL, Int) throws -> ThumbnailResult)?
    private let quickDecode: ((URL, Int) throws -> ThumbnailResult?)?
    /// Cancellable, size-aware decode hooks used by the built-in views so 256 KiB chunked SMB reads
    /// abort within ~2 ms when the user scrolls or navigates away.
    public var cancellableBoundedDecode: ((URL, Int, MediaVersion?, () -> Bool) throws -> ThumbnailResult)?
    public var cancellableQuickDecode: ((URL, Int, MediaVersion?, () -> Bool) throws -> ThumbnailResult?)?
    private let upgradesThumbnails: Bool
    private var files: [URL] = []
    private var listedItems: [MediaItem] = []
    private var liveVersions: [MediaVersion] = []
    public private(set) var memoryHits = 0
    public private(set) var diskHits = 0
    public private(set) var sourceDecodes = 0
    private var generation = 0
    private var wanted: [Int] = []
    private var visibleCount = 0
    private var pressure: MemoryPressureLevel = .normal
    // An NSCache eviction must not restart the same visible decode on every
    // completion. Cells own displayed images. A new viewport can request them again.
    private var delivered = Set<Job>()
    private var activeRequests: ArraySlice<Int> {
        wanted.prefix(pressure.allowsPrefetch ? wanted.count : visibleCount)
    }
    public var memoryBudget: Int { cache.totalCostLimit }
    /// Stage 1 background warming: quick 64–128 KiB header/embedded sweep across the whole folder
    /// so scrolling anywhere shows real pictures immediately.
    private var remainingQuickPrefetch = IndexSet()
    /// Stage 2 background warming: full-resolution 1536 px upgrade for JPEGs whose embedded EXIF
    /// preview was smaller than the tile, chunk-preemptible whenever the user moves.
    private var remainingPrefetch = IndexSet()
    private var prefetchStart: Int?
    private var prefetchJob: Job?
    private var interactionResumeWork: DispatchWorkItem?
    private var isUserInteracting = false
    private var failed = Set<Int>()
    private var sources: [Int: ThumbnailSource] = [:]
    private var pendingUpgrade = Set<Int>()
    private var inFlight = Set<Job>()
    private var paused = true
    private var bytesRead = 0
    // Worker-side admission checks between blocking stages; never synchronously wait for UI.
    private let demandLock = NSLock()
    private var liveDemand = Set<Job>()
    public private(set) var producedCount = 0
    public private(set) var cacheClears = 0

    public init(readBudget: Int = ThumbnailDecoder.defaultReadBudget,
                maxPixelSize: Int = 256, memoryBudget: Int? = nil,
                diskCache: ThumbnailCache? = nil,
                decode: @escaping (URL, Int) throws -> DecodedPreview = {
                    try PreviewDecoder.decode(url: $0, maxPixelSize: $1)
                },
                boundedDecode: ((URL, Int) throws -> ThumbnailResult)? = {
                    try ThumbnailDecoder.decode(url: $0, maxPixelSize: $1)
                },
                quickDecode: ((URL, Int) throws -> ThumbnailResult?)? = nil,
                upgradesThumbnails: Bool = false) {
        self.readBudget = readBudget; self.maxPixelSize = maxPixelSize
        self.decode = decode; self.boundedDecode = boundedDecode
        self.quickDecode = quickDecode; self.upgradesThumbnails = upgradesThumbnails
        // 默认供照片墙使用。列表在创建时传入自己的份额。
        self.diskCache = diskCache
        cache.totalCostLimit = memoryBudget ?? ThumbnailMemoryStore.preferredMemoryBudget.gridBytes
    }

    /// Capture immutable policy when the listing is installed. Workers must not
    /// read a browser's session or retain its views while waiting for a network file.
    public func configureMediaDecoding(volume: VolumeKind, tier: ThumbnailTier) {
        precondition(Thread.isMainThread)
        let budget = volume == .network ? ThumbnailDecoder.networkReadBudget : ThumbnailDecoder.defaultReadBudget
        readBudget = budget
        cancellableBoundedDecode = { url, edge, version, shouldContinue in
            if MediaKind(extension: url.pathExtension) == .video {
                let poster = try VideoPosterStore.shared.poster(for: url, maxPixelSize: edge, stamp: version,
                                                               shouldContinue: shouldContinue)
                return ThumbnailResult(image: poster.image, source: .full, bytesRead: 0,
                    sourceDimensions: (Int(poster.info.pixelSize.width), Int(poster.info.pixelSize.height)))
            }
            return try ThumbnailDecoder.decode(url: url, maxPixelSize: edge, readBudget: budget,
                                              satisfies: edge, knownFileSize: version?.size,
                                              shouldContinue: shouldContinue)
        }
        cancellableQuickDecode = { url, edge, version, shouldContinue in
            // 列表可用小预览。墙只接受 RAW 内嵌快图，避免普通 JPEG 先出现小图和黑边。
            if tier == .large {
                guard ThumbnailDecoder.rawExtensions.contains(url.pathExtension.lowercased()) else { return nil }
            } else if MediaKind(extension: url.pathExtension) == .video { return nil }
            return try ThumbnailDecoder.decodeQuickly(url: url, maxPixelSize: edge, readBudget: budget,
                minimumEdge: tier == .large ? 320 : 48, knownFileSize: version?.size, shouldContinue: shouldContinue)
        }
    }

    public func setMemoryBudget(_ value: Int) {
        let next = max(1, value)
        if next < cache.totalCostLimit { cache.removeAllObjects() }
        cache.totalCostLimit = next
    }

    public func setMemoryPressure(_ level: MemoryPressureLevel) {
        precondition(Thread.isMainThread)
        guard pressure != level else { return }
        pressure = level
        if !level.allowsPrefetch {
            prefetchJob = nil
            cache.removeAllObjects()
        }
        synchronizeDemand()
        pump()
    }

    public func notifyUserInteraction() {
        precondition(Thread.isMainThread)
        isUserInteracting = true
        if prefetchJob != nil {
            prefetchJob = nil
            synchronizeDemand()
        }
        interactionResumeWork?.cancel()
        let resume = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.isUserInteracting = false
            self.pump()
        }
        interactionResumeWork = resume
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: resume)
    }

    public func reset(files: [URL]) {
        precondition(Thread.isMainThread)
        interactionResumeWork?.cancel()
        interactionResumeWork = nil
        isUserInteracting = false
        listedItems = []
        generation += 1; self.files = files; liveVersions = []; memoryHits = 0; diskHits = 0; sourceDecodes = 0; wanted = []; failed = []
        delivered.removeAll()
        visibleCount = 0
        remainingQuickPrefetch.removeAll()
        remainingPrefetch.removeAll()
        prefetchStart = nil
        prefetchJob = nil
        sources = [:]; renderedEdges = [:]; pendingUpgrade = []
        producedCount = 0; cacheClears = 0; bytesRead = 0; paused = true
        cache.removeAllObjects(); synchronizeDemand()
    }
    /// Attributes already obtained by the current directory enumeration: cache hits need no
    /// additional source stat/SMB round trip. Source decodes still verify after reading.
    public func reset(items: [MediaItem], prefetching indices: IndexSet = []) {
        reset(files: items.map(\.url))
        listedItems = items
        liveVersions = items.map(\.version)
        let valid = indices.intersection(IndexSet(items.indices))
        remainingPrefetch = valid
        if quickDecode != nil || cancellableQuickDecode != nil {
            remainingQuickPrefetch = valid
        }
    }

    /// 跨视图借用像素时，隐藏视图的同一索引可能仍对应旧目录、旧排序或旧文件。
    public func preview(at index: Int, matching item: MediaItem) -> DecodedPreview? {
        guard files.indices.contains(index), liveVersions.indices.contains(index),
              files[index] == item.url, liveVersions[index] == item.version else { return nil }
        return preview(at: index)
    }

    public func preview(at index: Int) -> DecodedPreview? {
        if let hit = cache.object(forKey: NSNumber(value: index)) { return hit }
        guard files.indices.contains(index), liveVersions.indices.contains(index) else { return nil }
        return ThumbnailMemoryStore.shared.preview(url: files[index], version: liveVersions[index],
            edge: requestedPixelSize?(index) ?? maxPixelSize)
    }
    public func hasFailed(at index: Int) -> Bool { failed.contains(index) }
    public func hasFailedForTesting(at index: Int) -> Bool { hasFailed(at: index) }
    public func source(at index: Int) -> ThumbnailSource? { sources[index] }
    public var bytesTransferred: Int { bytesRead }
    public var decodedCount: Int { sources.count }
    public var wantedCount: Int { activeRequests.count }
    public var wantedIndicesForTesting: [Int] { Array(activeRequests) }
    public var isPausedForTesting: Bool { paused }

    public func setPaused(_ value: Bool) {
        precondition(Thread.isMainThread)
        guard paused != value else { return }
        paused = value
        if paused {
            delivered.removeAll()
            prefetchJob = nil
            interactionResumeWork?.cancel()
            interactionResumeWork = nil
            isUserInteracting = false
        }
        synchronizeDemand()
        pump()
    }
    public func request(indices: [Int], visibleCount: Int? = nil, prefetchFrom: Int? = nil) {
        precondition(Thread.isMainThread)
        let visibleLimit = visibleCount ?? indices.count
        var seen = Set<Int>()
        var requested = [Int]()
        var visible = 0
        for (offset, index) in indices.enumerated() where files.indices.contains(index) && seen.insert(index).inserted {
            requested.append(index)
            if offset < visibleLimit { visible += 1 }
        }
        if !paused, requested == wanted, visible == self.visibleCount,
           prefetchFrom == prefetchStart, requestedPixelSize == nil {
            if inFlight.isEmpty {
                delivered.removeAll(keepingCapacity: true)
                pump()
            }
            return
        }
        self.visibleCount = visible
        delivered.removeAll(keepingCapacity: true)
        wanted = requested
        prefetchStart = prefetchFrom
        prefetchJob = nil
        if !wanted.isEmpty || prefetchStart != nil { paused = false }
        synchronizeDemand()
        pump()
    }
    private func synchronizeDemand() {
        var demand = Set<Job>()
        if !paused {
            for index in activeRequests {
                demand.insert(job(for: index))
            }
            if let prefetchJob { demand.insert(prefetchJob) }
        }
        demandLock.lock()
        liveDemand = demand
        demandLock.unlock()
    }
    private func job(for index: Int, quickOnly: Bool = false) -> Job {
        Job(generation: generation, index: index,
            edge: requestedPixelSize?(index) ?? maxPixelSize,
            quickOnly: quickOnly)
    }
    private func isNeeded(_ job: Job) -> Bool {
        demandLock.lock(); defer { demandLock.unlock() }
        return liveDemand.contains(job)
    }
    private func pump() {
        guard !paused else { return }
        let stale = inFlight.contains { !isNeeded($0) }
        let base = pressure.concurrentJobs(maxConcurrentJobs)
        let limit = stale && pressure.allowsPrefetch ? base + 1 : base
        guard inFlight.count < limit else { return }
        var foregroundPending = false
        for index in activeRequests {
            let fgJob = job(for: index, quickOnly: false)
            if delivered.contains(fgJob) { continue }
            if inFlight.contains(fgJob) {
                foregroundPending = true
                continue
            }
            guard !failed.contains(index) else { continue }
            if preview(at: index) != nil, (renderedEdges[index] ?? 0) >= fgJob.edge,
               !pendingUpgrade.contains(index) {
                delivered.insert(fgJob)
                continue
            }
            if liveVersions.indices.contains(index), let hit = ThumbnailMemoryStore.shared.preview(
                url: files[index], version: liveVersions[index], edge: fgJob.edge) {
                cache.setObject(hit, forKey: NSNumber(value: index), cost: hit.cost)
                delivered.insert(fgJob)
                renderedEdges[index] = fgJob.edge; pendingUpgrade.remove(index)
                remainingQuickPrefetch.remove(index)
                remainingPrefetch.remove(index)
                sources[index] = .full
                memoryHits += 1; producedCount += 1; onReady?(index)
                continue
            }
            foregroundPending = true
            start(fgJob)
            if inFlight.count >= limit { return }
        }
        // Only warm the background when the user is idle and the current screen has no pending work.
        guard pressure.allowsPrefetch, !foregroundPending, !isUserInteracting, prefetchJob == nil,
              inFlight.count < 2, let prefetchStart else { return }

        // Stage 1: sweep the remaining folder for fast header/embedded previews (64 KiB for JPG,
        // ~512 KiB final oriented preview for RAW) so jumping anywhere has pixels in seconds.
        if let quickNext = remainingQuickPrefetch.integerGreaterThanOrEqualTo(prefetchStart) {
            if let hit = preview(at: quickNext) {
                remainingQuickPrefetch.remove(quickNext)
                if !hit.isQuick { remainingPrefetch.remove(quickNext) }
                DispatchQueue.main.async { [weak self] in self?.pump() }
                return
            }
            let stage1Job = job(for: quickNext, quickOnly: true)
            prefetchJob = stage1Job
            synchronizeDemand()
            if !inFlight.contains(stage1Job) { start(stage1Job) }
            return
        }

        // Stage 2: upgrade remaining small-preview JPEGs to full 1536 px cached thumbnails.
        guard let next = remainingPrefetch.integerGreaterThanOrEqualTo(prefetchStart) else { return }
        if let hit = preview(at: next), !hit.isQuick {
            remainingPrefetch.remove(next)
            DispatchQueue.main.async { [weak self] in self?.pump() }
            return
        }
        let background = job(for: next, quickOnly: false)
        prefetchJob = background
        synchronizeDemand()
        if !inFlight.contains(background) { start(background) }
    }

    private func start(_ job: Job) {
        inFlight.insert(job)
        let url = files[job.index]
        let source = sourcePreview?(job.index)
        let liveVersion = liveVersions.indices.contains(job.index) ? liveVersions[job.index] : nil
        let upgrading = !job.quickOnly && pendingUpgrade.contains(job.index)
        let disk = diskCache
        let drawn = targetPixelSize > 0 ? targetPixelSize : job.edge
        let cancellableBounded = cancellableBoundedDecode
        let cancellableQuick = cancellableQuickDecode
        worker.async { [weak self] in
            guard let self else { return }
            let keepGoing: () -> Bool = { [weak self] in self?.isNeeded(job) == true }
            var thumbnail: ThumbnailResult?
            var entry: ThumbnailCache.Entry?
            var diskHit = false
            var decodedSource = false
            var decodedVersion: MediaVersion?
            let result = Result<DecodedPreview?, Error> {
                try autoreleasepool {
                    guard keepGoing() else { throw CancellationError() }
                    let before = liveVersion ?? ThumbnailCache.stamp(of: url)
                    decodedVersion = before
                    let key = ThumbnailCache.Key(url: url, pixelSize: job.edge, stamp: before)
                    if !upgrading,
                       let hit = disk?.image(for: key), keepGoing() {
                        diskHit = true
                        thumbnail = ThumbnailResult(image: hit.image, source: hit.isQuick ? .embedded : .full,
                                                    bytesRead: 0, sourceDimensions: hit.sourceDimensions)
                        return DecodedPreview(image: hit.image, isQuick: hit.isQuick)
                    }
                    guard keepGoing() else { throw CancellationError() }
                    if let source {
                        let resized = try PreviewDecoder.resize(image: source.image, maxPixelSize: job.edge)
                        thumbnail = ThumbnailResult(image: resized.image, source: .full, bytesRead: 0, metadata: source.metadata)
                        return resized
                    }
                    decodedSource = true

                    if job.quickOnly {
                        let fast: ThumbnailResult?
                        if let cancellableQuick {
                            fast = try cancellableQuick(url, job.edge, liveVersion, keepGoing)
                        } else {
                            fast = try self.quickDecode?(url, job.edge)
                        }
                        guard keepGoing() else { throw CancellationError() }
                        guard let fast else { return nil }
                        thumbnail = fast
                        let isQuick = fast.source == .embedded && max(fast.image.width, fast.image.height) < drawn
                        let preview = DecodedPreview(image: fast.image, isQuick: isQuick)
                        if !isQuick {
                            entry = ThumbnailCache.Entry(url: url, pixelSize: job.edge, image: preview.image,
                                source: .full, stamp: before,
                                sourceDimensions: fast.sourceDimensions)
                        }
                        return preview
                    }

                    let preview: DecodedPreview
                    if !upgrading {
                        let fast: ThumbnailResult?
                        if let cancellableQuick {
                            fast = try cancellableQuick(url, job.edge, liveVersion, keepGoing)
                        } else {
                            fast = try self.quickDecode?(url, job.edge)
                        }
                        if let fast {
                            thumbnail = fast
                            let isQuick = fast.source == .embedded && max(fast.image.width, fast.image.height) < drawn
                            preview = DecodedPreview(image: fast.image, isQuick: isQuick)
                            // Fast embedded preview: publish immediately without paying extra SMB
                            // round trips for `pixelDimensions` or `stamp`.
                            if isQuick { return preview }
                        } else if let cancellableBounded {
                            let decoded = try cancellableBounded(url, job.edge, liveVersion, keepGoing)
                            thumbnail = decoded; preview = DecodedPreview(image: decoded.image)
                        } else if let bounded = self.boundedDecode {
                            let decoded = try bounded(url, job.edge)
                            thumbnail = decoded; preview = DecodedPreview(image: decoded.image)
                        } else {
                            preview = try self.decode(url, job.edge)
                        }
                    } else if let cancellableBounded {
                        let decoded = try cancellableBounded(url, job.edge, liveVersion, keepGoing)
                        thumbnail = decoded; preview = DecodedPreview(image: decoded.image)
                    } else if let bounded = self.boundedDecode {
                        let decoded = try bounded(url, job.edge)
                        thumbnail = decoded; preview = DecodedPreview(image: decoded.image)
                    } else {
                        preview = try self.decode(url, job.edge)
                    }

                    guard keepGoing() else { throw CancellationError() }
                    var geometry = thumbnail?.sourceDimensions
                    var metadata = thumbnail?.metadata ?? preview.metadata
                    if geometry == nil {
                        let info = ThumbnailDecoder.imageInfo(for: url)
                        geometry = info.dimensions
                        if let additional = info.metadata { metadata = additional.merging(metadata ?? PhotoMetadata()) }
                    }
                    if liveVersion == nil {
                        let after = ThumbnailCache.stamp(of: url)
                        guard before == after else { throw SourceVersionChanged() }
                    }
                    thumbnail = ThumbnailResult(image: preview.image,
                        source: thumbnail?.source ?? .full, bytesRead: thumbnail?.bytesRead ?? 0,
                        sourceDimensions: geometry, metadata: metadata)
                    if !preview.isQuick {
                        entry = ThumbnailCache.Entry(url: url, pixelSize: job.edge, image: preview.image,
                            source: .full, stamp: before,
                            sourceDimensions: geometry)
                    }
                    return preview
                }
            }
            DispatchQueue.main.async {
                let needed = self.isNeeded(job)
                self.inFlight.remove(job)
                if self.prefetchJob == job {
                    self.prefetchJob = nil
                    self.synchronizeDemand()
                }
                if needed {
                    if diskHit { self.diskHits += 1 }
                    if decodedSource { self.sourceDecodes += 1 }
                    switch result {
                    case .success(let maybePreview):
                        self.remainingQuickPrefetch.remove(job.index)
                        if let preview = maybePreview {
                            if let decodedVersion {
                                ThumbnailMemoryStore.shared.store(preview, url: url, version: decodedVersion, edge: job.edge)
                            }
                            self.cache.setObject(preview, forKey: NSNumber(value: job.index), cost: preview.cost)
                            let pixels = max(preview.image.width, preview.image.height)
                            self.renderedEdges[job.index] = self.upgradesThumbnails && preview.isQuick ? pixels : job.edge
                            if self.upgradesThumbnails && preview.isQuick && !upgrading {
                                self.pendingUpgrade.insert(job.index)
                            } else {
                                self.pendingUpgrade.remove(job.index)
                                if self.wanted.contains(job.index) {
                                    self.delivered.insert(self.job(for: job.index))
                                }
                                self.remainingPrefetch.remove(job.index)
                            }
                            if let thumbnail {
                                // 仅在任务仍属于当前清单时发布，旧缓存缺少字段时不重读原件。
                                if let metadata = thumbnail.metadata, self.listedItems.indices.contains(job.index) {
                                    let item = self.listedItems[job.index]
                                    (self.metadataCache ?? disk)?.storePhotoMetadata(metadata, for: item)
                                }
                                self.bytesRead += thumbnail.bytesRead
                                self.sources[job.index] = thumbnail.source
                                self.onThumbnail?(job.index, thumbnail)
                            }
                            self.producedCount += 1; self.onReady?(job.index)
                            if let entry { disk?.store(entry) }
                        }
                    case .failure(let error):
                        if !(error is CancellationError) {
                            self.remainingQuickPrefetch.remove(job.index)
                            if !job.quickOnly {
                                self.failed.insert(job.index)
                                self.remainingPrefetch.remove(job.index)
                                self.onReady?(job.index)
                            }
                        }
                    }
                }
                self.pump()
            }
        }
    }
}
