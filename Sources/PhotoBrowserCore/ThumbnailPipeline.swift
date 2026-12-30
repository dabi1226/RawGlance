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
    public static var preferredMemoryBudget: ThumbnailMemoryBudget { memoryBudget(defaults: BrowserStorage.defaults) }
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
        "\(url.browsingPath)|\(version.cacheKey)" as NSString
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

/// Latest-demand scheduler. Network rows get bounded headroom for stale and slow reads.
/// File attributes, cache reads and geometry probes never run on the main thread.
public final class ThumbnailPipeline {
    public var onReady: ((Int) -> Void)?
    public var onNetworkReadFailure: ((URL, Error) -> Void)?
    public var onThumbnail: ((Int, ThumbnailResult) -> Void)?
    public var sourcePreview: ((Int) -> DecodedPreview?)?
    public var diskCache: ThumbnailCache?
    /// 可单独指定摘要缓存。列表只借用照片墙的磁盘图，不另写一份小图。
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
    /// Check demand between bounded reads. An SMB call already in progress
    /// can only be abandoned once the system returns control.
    public var cancellableBoundedDecode: ((URL, Int, MediaVersion?, @escaping () -> Bool) throws -> ThumbnailResult)? {
        didSet { combinedRawProbe = false }
    }
    public var cancellableQuickDecode: ((URL, Int, MediaVersion?, () -> Bool) throws -> ThumbnailResult?)? {
        didSet { combinedRawProbe = false }
    }
    private var combinedRawProbe = false
    private var mediaTier: ThumbnailTier?
    private let upgradesThumbnails: Bool
    private var files: [URL] = []
    private var listedItems: [MediaItem] = []
    // The browser already holds the versioned listing. A second array of URLs and
    // timestamps on every keystroke/scan was linear work on the main thread.
    private var indices: Range<Int> { listedItems.isEmpty ? files.indices : listedItems.indices }
    private func url(at index: Int) -> URL { listedItems.isEmpty ? files[index] : listedItems[index].url }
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
    private var isNetworkList: Bool { network && mediaTier == .small }
    private var activeRequests: ArraySlice<Int> {
        let includeMargin = pressure.allowsPrefetch && !(network && isUserInteracting)
        return wanted.prefix(includeMargin ? wanted.count : visibleCount)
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
    // Disk hits must be able to reach the screen even when every source read
    // is waiting for SMB. Misses live only as long as their viewport demand.
    private var diskLookups = Set<Job>()
    private var diskMisses = Set<Job>()
    private var networkJobs = [Job: TimeInterval]()
    private var waitForLanding: DispatchWorkItem?
    private var slowRowCheck: DispatchWorkItem?
    private var expensiveNetworkJobs = Set<Job>()
    private var network = false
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
        network = volume == .network
        mediaTier = tier
        let budget = network ? ThumbnailDecoder.networkReadBudget : ThumbnailDecoder.defaultReadBudget
        readBudget = budget
        cancellableBoundedDecode = { url, edge, version, shouldContinue in
            if MediaKind(extension: url.pathExtension) == .video {
                let poster = try VideoPosterStore.shared.poster(for: url, maxPixelSize: edge, stamp: version,
                                                               shouldContinue: shouldContinue)
                return ThumbnailResult(image: poster.image, source: .full, bytesRead: 0,
                    sourceDimensions: (Int(poster.info.pixelSize.width), Int(poster.info.pixelSize.height)))
            }
            let raw = ThumbnailDecoder.rawExtensions.contains(url.pathExtension.lowercased())
            let result = try ThumbnailDecoder.decode(url: url, maxPixelSize: edge, readBudget: budget,
                satisfies: raw ? min(320, edge) : edge, knownFileSize: version?.size, network: volume == .network,
                shouldContinue: shouldContinue)
            guard shouldContinue() else { throw CancellationError() }
            if let version, !version.matchesEntry(at: url) { throw SourceVersionChanged() }
            return result
        }
        cancellableQuickDecode = { url, edge, version, shouldContinue in
            // 列表可用小预览。墙只接受 RAW 内嵌快图，避免普通 JPEG 先出现小图和黑边。
            if tier == .large {
                guard ThumbnailDecoder.rawExtensions.contains(url.pathExtension.lowercased()) else { return nil }
            } else if MediaKind(extension: url.pathExtension) == .video { return nil }
            let result = try ThumbnailDecoder.decodeQuickly(url: url, maxPixelSize: edge, readBudget: budget,
                minimumEdge: tier == .large ? 320 : 48, knownFileSize: version?.size,
                network: volume == .network, shouldContinue: shouldContinue)
            guard shouldContinue() else { throw CancellationError() }
            if result != nil, let version, !version.matchesEntry(at: url) { throw SourceVersionChanged() }
            return result
        }
        // The built-in full RAW path already probes for an embedded preview.
        // A separate quick miss would repeat the same 512 KiB and IFD seeks.
        combinedRawProbe = true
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
        let dropMargin = network && !isUserInteracting
        isUserInteracting = true
        if prefetchJob != nil || dropMargin {
            prefetchJob = nil
            synchronizeDemand()
        }
        interactionResumeWork?.cancel()
        let resume = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.isUserInteracting = false
            if self.network { self.synchronizeDemand() }
            self.pump()
        }
        interactionResumeWork = resume
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: resume)
    }

    public func reset(files: [URL]) {
        precondition(Thread.isMainThread)
        cancelWakeups()
        listedItems = []
        generation += 1; self.files = files; memoryHits = 0; diskHits = 0; sourceDecodes = 0; wanted = []; failed = []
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
        reset(files: [])
        listedItems = items
        let valid = indices.intersection(IndexSet(items.indices))
        remainingPrefetch = valid
        if quickDecode != nil || cancellableQuickDecode != nil {
            remainingQuickPrefetch = valid
        }
    }

    /// 跨视图借用像素时，隐藏视图的同一索引可能仍对应旧目录、旧排序或旧文件。
    public func preview(at index: Int, matching item: MediaItem) -> DecodedPreview? {
        guard listedItems.indices.contains(index), listedItems[index].url == item.url,
              listedItems[index].version == item.version else { return nil }
        return preview(at: index)
    }

    public func preview(at index: Int) -> DecodedPreview? {
        if let hit = cache.object(forKey: NSNumber(value: index)) { return hit }
        guard listedItems.indices.contains(index) else { return nil }
        return ThumbnailMemoryStore.shared.preview(url: listedItems[index].url, version: listedItems[index].version,
            edge: requestedPixelSize?(index) ?? maxPixelSize)
    }
    public func hasFailed(at index: Int) -> Bool { failed.contains(index) }

    /// After directory verification, remove only matching negative cache entries.
    /// The current viewport still determines which files may start work.
    public func retryNetworkFailures(_ urls: Set<URL>) {
        precondition(Thread.isMainThread)
        guard network, !failed.isEmpty else { return }
        failed = failed.filter { !urls.contains(url(at: $0)) }
        pump()
    }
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
            cancelWakeups()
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
        for (offset, index) in indices.enumerated() where self.indices.contains(index) && seen.insert(index).inserted {
            requested.append(index)
            if offset < visibleLimit { visible += 1 }
        }
        if !paused, requested == wanted, visible == self.visibleCount,
           prefetchFrom == prefetchStart, requestedPixelSize == nil {
            if inFlight.isEmpty && diskLookups.isEmpty {
                delivered.removeAll(keepingCapacity: true)
                pump()
            }
            return
        }
        // Never wait for scrolling to finish to show cached rows. Only defer
        // *new source opens* when dragging across disjoint viewports. Ordinary
        // line-by-line scrolling can keep filling the overlapping rows.
        if network && isUserInteracting && visible > 0 &&
            (waitForLanding != nil || seen.isDisjoint(with: wanted.prefix(self.visibleCount))) {
            waitForLanding?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.waitForLanding = nil
                self?.pump()
            }
            waitForLanding = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.055, execute: work)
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
        if !diskMisses.isEmpty { diskMisses.formIntersection(demand) }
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

    private func expensiveNetworkSource(_ index: Int) -> Bool {
        guard network, listedItems.indices.contains(index) else { return false }
        let item = listedItems[index]
        if item.kind == .video { return true }
        switch item.url.pathExtension.lowercased() {
        case "dng", "rw2", "orf", "srw", "srw2", "tiff", "tif": return true
        default: return item.kind != .raw && item.size > ThumbnailDecoder.maximumBufferedSourceBytes
        }
    }

    private func cancelWakeups() {
        interactionResumeWork?.cancel()
        interactionResumeWork = nil
        isUserInteracting = false
        waitForLanding?.cancel()
        waitForLanding = nil
        slowRowCheck?.cancel()
        slowRowCheck = nil
    }

    // An outstanding SMB call cannot be preempted safely. Keep the original
    // job and all its version checks. After 250 ms another visible row can
    // start without waiting for a completion or another scroll notification.
    // One wakeup covers the whole list. Do not poll a stalled mount.
    private func watchSlowRows(since now: TimeInterval) {
        guard isNetworkList, pressure.allowsPrefetch, slowRowCheck == nil, visibleCount > 0,
              let next = networkJobs.values.filter({ $0 > now }).min() else { return }
        let check = DispatchWorkItem { [weak self] in
            self?.slowRowCheck = nil
            self?.pump()
        }
        slowRowCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, next - ProcessInfo.processInfo.systemUptime),
                                     execute: check)
    }

    private func pump() {
        guard !paused else { return }
        let now = ProcessInfo.processInfo.systemUptime
        defer { watchSlowRows(since: now) }
        let stale = inFlight.contains { !isNeeded($0) }
        let base = pressure.concurrentJobs(maxConcurrentJobs)
        // Two normal source reads, at most two replacements for slow reads,
        // and one for a superseded viewport. Disk lookups are independent.
        let slow = isNetworkList && pressure.allowsPrefetch
            ? min(2, networkJobs.values.filter { $0 <= now }.count) : 0
        let limit = base + (stale && pressure.allowsPrefetch ? 1 : 0) + slow
        // Stale SMB calls can remain in the kernel for minutes. Keep local slots usable.
        let remote = network ? 0 : networkJobs.count
        let lookupCache = (mediaTier == .small || network) && !listedItems.isEmpty && (diskCache?.currentByteLimit ?? 0) > 0
            ? diskCache : nil
        let lookupLimit = pressure.concurrentJobs(2)
        func canReadSource() -> Bool { inFlight.count - remote < limit }
        guard canReadSource() || (lookupCache != nil && diskLookups.count < lookupLimit) else { return }
        var foregroundPending = false
        var deferredRow: Job?
        for (position, index) in activeRequests.enumerated() {
            // A margin JPEG must not take the last slot from a visible RAW.
            if network && position == visibleCount && foregroundPending { break }
            let fgJob = job(for: index, quickOnly: false)
            if delivered.contains(fgJob) { continue }
            if inFlight.contains(fgJob) || diskLookups.contains(fgJob) {
                foregroundPending = true
                continue
            }
            guard !failed.contains(index) else { continue }
            // The list already filled visible memory hits when it submitted
            // this range. Recheck a row just before dispatch, not every time
            // an unrelated disk lookup finishes while its lane is occupied.
            let lookup = !diskMisses.contains(fgJob) && !pendingUpgrade.contains(index) ? lookupCache : nil
            if lookupCache != nil {
                let available = lookup != nil ? diskLookups.count < lookupLimit
                                              : waitForLanding == nil && canReadSource()
                if !available {
                    foregroundPending = true
                    continue
                }
            }
            if (renderedEdges[index] ?? 0) >= fgJob.edge, !pendingUpgrade.contains(index),
               preview(at: index) != nil {
                delivered.insert(fgJob)
                continue
            }
            if listedItems.indices.contains(index), let hit = ThumbnailMemoryStore.shared.preview(
                url: listedItems[index].url, version: listedItems[index].version, edge: fgJob.edge) {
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
            if let lookup {
                start(fgJob, lookup: lookup)
                continue
            }
            guard canReadSource() else { continue }
            if network && waitForLanding != nil { continue }
            if isNetworkList {
                // The two reserves are for visible work only.
                if position >= visibleCount && inFlight.count >= base { continue }
            }
            // On a single slow share even the stale-work allowance can be
            // occupied. Keep one lane for an ordinary visible photo.
            if expensiveNetworkSource(index), expensiveNetworkJobs.count >= max(1, limit - 1) {
                if isNetworkList && position < visibleCount && deferredRow == nil { deferredRow = fgJob }
                continue
            }
            start(fgJob)
            if !canReadSource(), lookupCache == nil || diskLookups.count >= lookupLimit { return }
        }
        // No ordinary visible rows left, including pending disk misses.
        if let deferredRow, diskLookups.isEmpty, canReadSource() { start(deferredRow) }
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

    private func start(_ job: Job, lookup: ThumbnailCache? = nil) {
        if lookup != nil {
            diskLookups.insert(job)
        } else {
            inFlight.insert(job)
            if network { networkJobs[job] = ProcessInfo.processInfo.systemUptime + 0.25 }
            if expensiveNetworkSource(job.index) { expensiveNetworkJobs.insert(job) }
        }
        let url = self.url(at: job.index)
        let combined = combinedRawProbe && ThumbnailDecoder.rawExtensions.contains(url.pathExtension.lowercased())
        let source = lookup == nil ? sourcePreview?(job.index) : nil
        let listed = listedItems.indices.contains(job.index) ? listedItems[job.index] : nil
        let liveVersion = listed?.version
        let upgrading = !job.quickOnly && pendingUpgrade.contains(job.index)
        let visible = !job.quickOnly && wanted.prefix(visibleCount).contains(job.index)
        let small = mediaTier == .small
        let disk = small ? nil : diskCache
        let alreadyLookedUp = diskMisses.contains(job)
        let summaries = metadataCache ?? diskCache
        let needsGeometry = !small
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
            let result: Result<DecodedPreview?, Error> = ImageDecodeWorker.request(visible: visible) {
                try autoreleasepool {
                    guard keepGoing() else { throw CancellationError() }
                    let before = liveVersion ?? ThumbnailCache.stamp(of: url)
                    decodedVersion = before
                    let hit: ThumbnailCache.Hit?
                    if let lookup, let listed {
                        hit = small ? lookup.rowImage(for: listed, edge: job.edge)
                                    : lookup.localWallImage(for: listed, edge: job.edge)
                    } else if let disk, !upgrading, !alreadyLookedUp {
                        hit = disk.image(for: .init(url: url, pixelSize: job.edge, stamp: before))
                    } else {
                        hit = nil
                    }
                    guard keepGoing() else { throw CancellationError() }
                    if let hit {
                        diskHit = true
                        thumbnail = ThumbnailResult(image: hit.image, source: hit.isQuick ? .embedded : .full,
                                                    bytesRead: 0, sourceDimensions: hit.sourceDimensions)
                        return DecodedPreview(image: hit.image, isQuick: hit.isQuick)
                    }
                    if lookup != nil { return nil }
                    if let source {
                        let resized = try PreviewDecoder.resize(image: source.image, maxPixelSize: job.edge)
                        thumbnail = ThumbnailResult(image: resized.image, source: .full, bytesRead: 0, metadata: source.metadata)
                        return resized
                    }
                    decodedSource = true

                    if job.quickOnly {
                        guard !url.isSSHLibrary else { return nil }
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
                    // Movies share the versioned poster store for both file and SSH URLs.
                    if url.isSSHLibrary, listed?.kind != .video {
                        guard let listed else { throw SSHLibraryError.removed }
                        let remote = try SSHLibraryStore.shared.thumbnail(listed, edge: job.edge, preferEmbedded: small, needed: keepGoing)
                        thumbnail = remote
                        preview = DecodedPreview(image: remote.image)
                    } else if !upgrading && !combined {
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
                    // A list row has a fixed icon box. If the JPEG's SOF is beyond
                    // its EXIF preview, reopening the original for dimensions
                    // needlessly delays the row. Keep metadata from the first read.
                    if needsGeometry && geometry == nil && url.isFileURL {
                        let info = ThumbnailDecoder.imageInfo(for: url, shouldContinue: keepGoing)
                        guard keepGoing() else { throw CancellationError() }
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
                        let info = listed?.kind == .video ? VideoPosterStore.shared.cachedInfo(for: url, stamp: before) : nil
                        entry = ThumbnailCache.Entry(url: url, pixelSize: job.edge, image: preview.image,
                            source: .full, stamp: before, sourceDimensions: geometry,
                            videoDuration: info?.hasDuration == true ? info?.duration : nil)
                    }
                    return preview
                }
            }
            DispatchQueue.main.async {
                let needed = self.isNeeded(job)
                self.diskLookups.remove(job)
                self.inFlight.remove(job)
                self.expensiveNetworkJobs.remove(job)
                let wasNetwork = self.networkJobs.removeValue(forKey: job) != nil
                if self.prefetchJob == job {
                    self.prefetchJob = nil
                    self.synchronizeDemand()
                }
                if needed {
                    if diskHit { self.diskHits += 1 }
                    if decodedSource { self.sourceDecodes += 1 }
                    switch result {
                    case .success(let maybePreview):
                        if lookup != nil && maybePreview == nil { self.diskMisses.insert(job) }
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
                                    summaries?.storePhotoMetadata(metadata, for: item)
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
                                if wasNetwork { self.onNetworkReadFailure?(url, error) }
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
