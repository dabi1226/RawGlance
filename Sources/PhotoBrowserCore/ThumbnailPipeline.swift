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
    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
    /// 共享像素池的上限，设置页可改。
    ///
    /// 池子里全是可再生数据：系统一有内存压力就会被清空（下面注册了内存压力通知），所以把它给足
    /// 是拿"可回收内存"换"翻回去立刻有图"。实测：像素在池子里时跳转延迟是 0，只能落磁盘时是
    /// 几十到上百毫秒。
    public private(set) var budget: Int

    /// 设置页存的偏好（GiB）。没存过时按物理内存的 1/4 取，最多 16 GiB——48 GB 的机器上就是 12 GiB，
    /// 够放下一个上千张目录的全部 1536 档位图，又不会把机器吃到发紧。
    public static let memoryBudgetKey = "ThumbnailMemoryBudgetGiB"

    public static var preferredBudget: Int {
        let gib = UserDefaults.standard.integer(forKey: memoryBudgetKey)
        if gib > 0 { return gib * 1024 * 1024 * 1024 }
        let quarter = Int(ProcessInfo.processInfo.physicalMemory / 4)
        return min(quarter, 16 * 1024 * 1024 * 1024)
    }

    public init(budget: Int? = nil) {
        let budget = budget ?? ThumbnailMemoryStore.preferredBudget
        self.budget = budget; cache.totalCostLimit = budget
        pressure.setEventHandler { [weak self] in self?.cache.removeAllObjects() }
        pressure.resume()
    }
    deinit { pressure.cancel() }

    /// 改上限。调大立刻生效（后续解码就按新额度装）；调小由 `NSCache` 自己按额度淘汰。
    public func setBudget(_ value: Int) {
        let clamped = max(256 * 1024 * 1024, value)
        storeLock.lock(); budget = clamped; cache.totalCostLimit = clamped; storeLock.unlock()
    }

    public func removeAll() { cache.removeAllObjects() }
    private func key(_ url: URL, _ version: (size: Int64, modified: TimeInterval)) -> NSString {
        "\(url.standardizedFileURL.path)|\(version.size)|\(version.modified.bitPattern)" as NSString
    }
    public func preview(url: URL, version: (size: Int64, modified: TimeInterval), edge: Int) -> DecodedPreview? {
        guard let entry = cache.object(forKey: key(url, version)), entry.edge >= edge else { return nil }
        return entry.preview
    }
    public func store(_ preview: DecodedPreview, url: URL, version: (size: Int64, modified: TimeInterval), edge: Int) {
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
    public var cancellableBoundedDecode: ((URL, Int, Int64?, () -> Bool) throws -> ThumbnailResult)?
    public var cancellableQuickDecode: ((URL, Int, Int64?, () -> Bool) throws -> ThumbnailResult?)?
    private let upgradesThumbnails: Bool
    private var files: [URL] = []
    private var liveVersions: [(size: Int64, modified: TimeInterval)] = []
    public private(set) var memoryHits = 0
    public private(set) var diskHits = 0
    public private(set) var sourceDecodes = 0
    private var generation = 0
    private var wanted: [Int] = []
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
        // 每层管线自己的小块缓存。内存里是两层（这里 + 共享池），两层都给一整份额度的话实际占用会
        // 翻倍，所以这里取共享池额度的 1/4，合计等于用户设的那个数。
        self.diskCache = diskCache
        cache.totalCostLimit = memoryBudget ?? max(64 * 1024 * 1024, ThumbnailMemoryStore.shared.budget / 4)
    }

    /// 设置页改内存上限时调用。调小由 `NSCache` 按额度淘汰，不需要手工清。
    public func setMemoryBudget(_ value: Int) {
        cache.totalCostLimit = max(64 * 1024 * 1024, value)
    }

    /// 用户正在滚动时立即掐断后台预热任务，把 100% 的 SMB 管道留给当前视口；停手 150ms 后自动续接预热。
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
        generation += 1; self.files = files; liveVersions = []; memoryHits = 0; diskHits = 0; sourceDecodes = 0; wanted = []; failed = []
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
        liveVersions = items.map { ($0.size, $0.modifiedInterval) }
        let valid = indices.intersection(IndexSet(items.indices))
        remainingPrefetch = valid
        if quickDecode != nil || cancellableQuickDecode != nil {
            remainingQuickPrefetch = valid
        }
    }

    public func preview(at index: Int) -> DecodedPreview? {
        if let hit = cache.object(forKey: NSNumber(value: index)) { return hit }
        // A small local cache (notably the filmstrip) may evict borrowed large pixels.
        // They remain drawable from the shared store without re-decoding or flickering.
        guard files.indices.contains(index), liveVersions.indices.contains(index) else { return nil }
        return ThumbnailMemoryStore.shared.preview(url: files[index], version: liveVersions[index],
            edge: requestedPixelSize?(index) ?? maxPixelSize)
    }
    public func hasFailed(at index: Int) -> Bool { failed.contains(index) }
    public func hasFailedForTesting(at index: Int) -> Bool { hasFailed(at: index) }
    public func source(at index: Int) -> ThumbnailSource? { sources[index] }
    public var bytesTransferred: Int { bytesRead }
    public var decodedCount: Int { sources.count }
    public var wantedCount: Int { wanted.count }
    public var wantedIndicesForTesting: [Int] { wanted }
    public var isPausedForTesting: Bool { paused }

    public func setPaused(_ value: Bool) {
        precondition(Thread.isMainThread)
        guard paused != value else { return }
        paused = value
        if paused {
            prefetchJob = nil
            interactionResumeWork?.cancel()
            interactionResumeWork = nil
            isUserInteracting = false
        }
        synchronizeDemand()
        pump()
    }
    public func request(indices: [Int], prefetchFrom: Int? = nil) {
        precondition(Thread.isMainThread)
        var seen = Set<Int>()
        let requested = indices.filter { files.indices.contains($0) && seen.insert($0).inserted }
        if !paused, requested == wanted, prefetchFrom == prefetchStart, requestedPixelSize == nil {
            if inFlight.isEmpty { pump() }
            return
        }
        wanted = requested
        prefetchStart = prefetchFrom
        prefetchJob = nil
        if !wanted.isEmpty || prefetchStart != nil { paused = false }
        synchronizeDemand()
        pump()
    }
    private func synchronizeDemand() {
        var demand = paused ? [] : Set(wanted.map { job(for: $0, quickOnly: false) })
        if !paused, let prefetchJob { demand.insert(prefetchJob) }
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
        let base = max(1, maxConcurrentJobs)
        let limit = stale ? base + 1 : base
        guard inFlight.count < limit else { return }
        var foregroundPending = false
        for index in wanted {
            let fgJob = job(for: index, quickOnly: false)
            if inFlight.contains(fgJob) {
                foregroundPending = true
                continue
            }
            guard !failed.contains(index) else { continue }
            if preview(at: index) != nil, (renderedEdges[index] ?? 0) >= fgJob.edge,
               !pendingUpgrade.contains(index) { continue }
            if liveVersions.indices.contains(index), let hit = ThumbnailMemoryStore.shared.preview(
                url: files[index], version: liveVersions[index], edge: fgJob.edge) {
                cache.setObject(hit, forKey: NSNumber(value: index), cost: hit.cost)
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
        guard !foregroundPending, !isUserInteracting, prefetchJob == nil,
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
            var decodedVersion: (size: Int64, modified: TimeInterval)?
            let result = Result<DecodedPreview?, Error> {
                try autoreleasepool {
                    guard keepGoing() else { throw CancellationError() }
                    let before = liveVersion ?? ThumbnailCache.stamp(of: url)
                    decodedVersion = before
                    let key = ThumbnailCache.Key(url: url, pixelSize: job.edge, stamp: before)
                    if !upgrading, let hit = disk?.image(for: key), keepGoing() {
                        diskHit = true
                        thumbnail = ThumbnailResult(image: hit.image, source: hit.isQuick ? .embedded : .full,
                                                    bytesRead: 0, sourceDimensions: hit.sourceDimensions)
                        return DecodedPreview(image: hit.image, isQuick: hit.isQuick)
                    }
                    guard keepGoing() else { throw CancellationError() }
                    if let source {
                        let resized = try PreviewDecoder.resize(image: source.image, maxPixelSize: job.edge)
                        thumbnail = ThumbnailResult(image: resized.image, source: .full, bytesRead: 0)
                        return resized
                    }
                    decodedSource = true

                    if job.quickOnly {
                        let fast: ThumbnailResult?
                        if let cancellableQuick {
                            fast = try cancellableQuick(url, job.edge, liveVersion?.size, keepGoing)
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
                                source: .full, fileSize: before.size, modified: before.modified,
                                sourceDimensions: fast.sourceDimensions)
                        }
                        return preview
                    }

                    let preview: DecodedPreview
                    if !upgrading {
                        let fast: ThumbnailResult?
                        if let cancellableQuick {
                            fast = try cancellableQuick(url, job.edge, liveVersion?.size, keepGoing)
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
                            let decoded = try cancellableBounded(url, job.edge, liveVersion?.size, keepGoing)
                            thumbnail = decoded; preview = DecodedPreview(image: decoded.image)
                        } else if let bounded = self.boundedDecode {
                            let decoded = try bounded(url, job.edge)
                            thumbnail = decoded; preview = DecodedPreview(image: decoded.image)
                        } else {
                            preview = try self.decode(url, job.edge)
                        }
                    } else if let cancellableBounded {
                        let decoded = try cancellableBounded(url, job.edge, liveVersion?.size, keepGoing)
                        thumbnail = decoded; preview = DecodedPreview(image: decoded.image)
                    } else if let bounded = self.boundedDecode {
                        let decoded = try bounded(url, job.edge)
                        thumbnail = decoded; preview = DecodedPreview(image: decoded.image)
                    } else {
                        preview = try self.decode(url, job.edge)
                    }

                    guard keepGoing() else { throw CancellationError() }
                    let geometry = thumbnail?.sourceDimensions ?? ThumbnailDecoder.pixelDimensions(of: url)
                    if liveVersion == nil {
                        let after = ThumbnailCache.stamp(of: url)
                        guard before == after else { throw SourceVersionChanged() }
                    }
                    thumbnail = ThumbnailResult(image: preview.image,
                        source: thumbnail?.source ?? .full, bytesRead: thumbnail?.bytesRead ?? 0,
                        sourceDimensions: geometry)
                    if !preview.isQuick {
                        entry = ThumbnailCache.Entry(url: url, pixelSize: job.edge, image: preview.image,
                            source: .full, fileSize: before.size, modified: before.modified,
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
                            self.renderedEdges[job.index] = (self.upgradesThumbnails && preview.isQuick)
                                ? max(preview.image.width, preview.image.height)
                                : job.edge
                            if self.upgradesThumbnails && preview.isQuick && !upgrading {
                                self.pendingUpgrade.insert(job.index)
                            } else {
                                self.pendingUpgrade.remove(job.index)
                                self.remainingPrefetch.remove(job.index)
                            }
                            if let thumbnail {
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
