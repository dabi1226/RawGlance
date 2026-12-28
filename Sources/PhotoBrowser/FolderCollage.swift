import AppKit
import PhotoBrowserCore

/// 文件夹 2×2 智能拼贴管线：
/// 1. 前景视口 6 路并发抽样，子目录 `modified` 未变时直接命中本机轻量样本快照（0 次 SMB 子目录枚举）；
/// 2. 网络卷采用两阶段渲染：首轮仅读 `64 KiB` JPEG EXIF 缩略图或 `~512 KiB` RAW 容器内嵌预览秒出拼贴，
///    再于空闲后台低并发提清并落入 `ThumbnailCache`；
/// 3. 交互滚动、拖拽改宽或点击进入子目录时 2ms 内让出全部 SMB 管道与主线程，空闲时后台预热同目录剩余文件夹。
final class FolderPreviewProvider {
    static let shared = FolderPreviewProvider()
    struct Preview { let image: CGImage; let imageCount: Int }

    private struct Entry {
        let preview: Preview?
        let isQuick: Bool
        let generation: Int
        let cost: Int
        var used: UInt64
    }

    private struct Request {
        // 同一格滚出再滚回时，路径和尺寸完全相同，只有请求本身能区分两次需求。
        let id = UUID()
        let folder: URL
        let folderModified: TimeInterval?
        let size: Int
        let isNetwork: Bool
        let generation: Int
        var callbacks: [AnyHashable: (Preview?) -> Void]
    }

    private struct UpgradeTask {
        let folder: URL
        let size: Int
        let generation: Int
        let items: [MediaItem]
    }

    struct PrefetchTarget {
        let folder: URL
        let modified: TimeInterval?
    }

    private static let sizeTiers = [256, 384, 576, 1024, 1536]
    static func tieredQuadrant(_ requested: Int) -> Int {
        sizeTiers.first { $0 >= requested } ?? sizeTiers.last!
    }

    private static func constituentEdge(for quadrantSize: Int) -> Int {
        quadrantSize <= ThumbnailTier.small.pixels ? ThumbnailTier.small.pixels : ThumbnailTier.large.pixels
    }

    /// 后台提清完成时通知网格就地换上高清拼贴。
    var onUpgrade: ((URL, Int, Preview) -> Void)?

    private let worker = DispatchQueue(label: "PhotoBrowser.folderPreview", qos: .userInitiated, attributes: .concurrent)
    private let backgroundWorker = DispatchQueue(label: "PhotoBrowser.folderPreview.bg", qos: .utility, attributes: .concurrent)
    private let disk: ThumbnailCache
    private let scan: (URL) throws -> [MediaItem]
    private let decode: (URL, Int) throws -> DecodedPreview
    private var cache: [String: Entry] = [:]
    private var folderDates: [String: TimeInterval] = [:]
    private var cachedBytes = 0
    private var requests: [String: Request] = [:]
    private var order: [String] = []
    private var running = Set<UUID>()

    private var upgradeQueue: [String: UpgradeTask] = [:]
    private var upgradeOrder: [String] = []
    private var runningBackground = Set<String>()
    private var invalidatedBackground = Set<String>()

    private var prefetchQueue: [PrefetchTarget] = []
    private var prefetchRevision = 0
    private var prefetchSize: Int = 384
    private var prefetchIsNetwork = false

    private var isUserInteracting = false
    private var paused = false
    private var visibilityRevision = 0
    private var interactionResumeWork: DispatchWorkItem?

    private var generation = 0
    private var clock: UInt64 = 0
    private let lock = NSLock()
    private var live = Set<UUID>()
    private var liveBackground = Set<String>()
    private var pressure: MemoryPressureLevel = .normal
    private let memoryBudget: Int
    private(set) var memoryHits = 0
    private(set) var diskHits = 0
    private(set) var sourceDecodes = 0
    private(set) var scans = 0
    var pendingCountForTesting: Int { requests.count }
    var activeBackgroundCountForTesting: Int { runningBackground.count }

    private let usesDefaultDecoder: Bool
    private let usesDefaultScanner: Bool

    init(diskCache: ThumbnailCache = .shared, memoryBudget: Int = 256 * 1024 * 1024,
         scan: ((URL) throws -> [MediaItem])? = nil,
         decode: ((URL, Int) throws -> DecodedPreview)? = nil) {
        disk = diskCache
        self.memoryBudget = memoryBudget
        self.usesDefaultScanner = scan == nil
        self.scan = scan ?? { try FolderPreviewProvider.pictures(in: $0) }
        self.usesDefaultDecoder = decode == nil
        self.decode = decode ?? { url, edge in
            let res = try ThumbnailDecoder.decode(url: url, maxPixelSize: edge, satisfies: edge)
            return DecodedPreview(image: res.image)
        }
    }

    func setMemoryPressure(_ level: MemoryPressureLevel) {
        precondition(Thread.isMainThread)
        guard pressure != level else { return }
        pressure = level
        if !level.allowsPrefetch {
            cache.removeAll()
            cachedBytes = 0
        }
        synchronize()
        pump()
    }

    /// 离开照片墙后暂停整个拼贴管线。仅把可见集合置空会让后台以为可以开始预热。
    func setPaused(_ value: Bool) {
        precondition(Thread.isMainThread)
        guard paused != value else { return }
        paused = value
        if value {
            visibilityRevision &+= 1
            interactionResumeWork?.cancel()
            interactionResumeWork = nil
            isUserInteracting = false
        }
        synchronize()
        if !value { pump() }
    }

    func reset() {
        precondition(Thread.isMainThread)
        interactionResumeWork?.cancel()
        interactionResumeWork = nil
        isUserInteracting = false
        generation += 1
        // 上一代拼贴已经不能命中，立即归还像素内存。
        cache.removeAll()
        cachedBytes = 0
        folderDates.removeAll()
        requests.removeAll()
        order.removeAll()
        upgradeQueue.removeAll()
        upgradeOrder.removeAll()
        prefetchQueue.removeAll()
        synchronize()
    }

    /// 只丢弃改动目录的各档拼贴（含空结果）。已开始的任务仍占并发槽，
    /// 直到退出来，避免相同路径的新请求接收旧结果。
    func invalidate(_ folders: Set<URL>) {
        precondition(Thread.isMainThread)
        guard !folders.isEmpty else { return }
        for folder in folders {
            let path = folder.standardizedFileURL.path
            folderDates[path] = nil
            for size in Self.sizeTiers {
                let key = "\(path)|\(size)"
                if let old = cache.removeValue(forKey: key) { cachedBytes -= old.cost }
                requests["\(generation)|\(key)"] = nil
                upgradeQueue["\(generation)|up|\(key)"] = nil
                for job in ["\(generation)|up|\(key)", "\(generation)|pf|\(key)"] where runningBackground.contains(job) {
                    invalidatedBackground.insert(job)
                }
            }
        }
        order.removeAll { requests[$0] == nil }
        upgradeOrder.removeAll { upgradeQueue[$0] == nil }
        prefetchQueue.removeAll { folders.contains($0.folder) }
        synchronize()
    }

    private func observe(_ folder: URL, modified: TimeInterval?) -> String {
        let path = folder.standardizedFileURL.path
        if let modified {
            if let previous = folderDates[path], previous != modified { invalidate([folder]) }
            folderDates[path] = modified
        }
        return path
    }

    /// 滚动或交互改宽期间暂停后台预热与二阶段大图提清，把 100% 带宽与主线程帧预算留给当前交互。
    func notifyUserInteraction() {
        precondition(Thread.isMainThread)
        isUserInteracting = true
        synchronize()
        interactionResumeWork?.cancel()
        let resume = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.isUserInteracting = false
            self.synchronize()
            self.pump()
        }
        interactionResumeWork = resume
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: resume)
    }

    func setVisibleFolders(_ folders: Set<URL>) {
        let paths = Set(folders.map { $0.standardizedFileURL.path })
        requests = requests.filter { paths.contains($0.value.folder.standardizedFileURL.path) }
        order.removeAll { requests[$0] == nil }
        synchronize()
        pump()
    }

    /// 登记当前目录下尚未进入视口的文件夹，待前景全部就绪且用户空闲时静默预热，随意拖拽滚动条即可 0ms 命中内存。
    func setPrefetchFolders(_ targets: [PrefetchTarget], quadrant: Int, isNetwork: Bool) {
        precondition(Thread.isMainThread)
        let size = Self.tieredQuadrant(quadrant)
        prefetchRevision &+= 1
        prefetchSize = size
        prefetchIsNetwork = isNetwork
        // popNextPrefetchTarget() checks the cache just before admission. Repeating
        // that work for every candidate here would stall the scrolling thread.
        prefetchQueue = targets.reversed()
        synchronize()
        pump()
    }

    /// 同步 O(1) 内存查询（含更高档位向下兼容复用），供滚动建格时直接拿图上屏，彻底消除先闪一下粉色空文件夹图标。
    func cachedPreview(folder: URL, quadrant: Int, folderModified: TimeInterval? = nil) -> Preview? {
        precondition(Thread.isMainThread)
        let size = Self.tieredQuadrant(quadrant)
        let path = observe(folder, modified: folderModified)
        guard let found = lookupCachedEntry(path: path, minSize: size) else { return nil }
        clock += 1
        var updated = found.entry
        updated.used = clock
        cache[found.key] = updated
        return updated.preview
    }

    private func lookupCachedEntry(path: String, minSize: Int) -> (key: String, entry: Entry)? {
        let exactKey = "\(path)|\(minSize)"
        if let exact = cache[exactKey], exact.generation == generation {
            return (exactKey, exact)
        }
        for tier in Self.sizeTiers where tier > minSize {
            let largerKey = "\(path)|\(tier)"
            if let larger = cache[largerKey], larger.generation == generation,
               larger.preview != nil || !larger.isQuick {
                return (largerKey, larger)
            }
        }
        return nil
    }

    /// 与前台复用相同的版本判定。当前档位的快图已有提清任务，无需再次采样。
    private func shouldPrefetch(path: String, size: Int) -> Bool {
        guard let hit = lookupCachedEntry(path: path, minSize: size) else { return true }
        return hit.entry.isQuick && hit.key != "\(path)|\(size)"
    }

    func request(folder: URL, quadrant: Int, subscriber: AnyHashable = UUID(),
                 folderModified: TimeInterval? = nil, isNetwork: Bool = false,
                 completion: @escaping (Preview?) -> Void) {
        precondition(Thread.isMainThread)
        let size = Self.tieredQuadrant(quadrant)
        let path = observe(folder, modified: folderModified)
        let cacheKey = "\(path)|\(size)"
        // A reused cell or a new zoom size supersedes that subscriber's old request.
        for key in Array(requests.keys) where requests[key]?.folder != folder || requests[key]?.size != size {
            requests[key]?.callbacks.removeValue(forKey: subscriber)
            if requests[key]?.callbacks.isEmpty == true { requests.removeValue(forKey: key) }
        }
        order.removeAll { requests[$0] == nil }
        synchronize()
        clock += 1
        if let hit = lookupCachedEntry(path: path, minSize: size) {
            var updated = hit.entry
            updated.used = clock
            cache[hit.key] = updated
            completion(updated.preview)
            return
        }
        let key = "\(generation)|\(cacheKey)"
        if requests[key] != nil {
            requests[key]?.callbacks[subscriber] = completion
            return
        }
        requests[key] = Request(folder: folder, folderModified: folderModified, size: size,
                                isNetwork: isNetwork, generation: generation,
                                callbacks: [subscriber: completion])
        order.append(key)
        synchronize()
        pump()
    }

    private func synchronize() {
        let activeFG: Set<UUID> = paused ? [] : Set(requests.values.map(\.id))
        let activeBG: Set<String> = paused || isUserInteracting || !pressure.allowsPrefetch ? [] :
            runningBackground.filter { $0.hasPrefix("\(generation)|") && !invalidatedBackground.contains($0) }
        lock.lock()
        live = activeFG
        liveBackground = activeBG
        lock.unlock()
    }

    private func needed(_ id: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return live.contains(id)
    }

    private func backgroundNeeded(_ key: String, expectedGen: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return liveBackground.contains(key) && key.hasPrefix("\(expectedGen)|")
    }

    private func storeEntry(_ preview: Preview?, isQuick: Bool, forKey cacheKey: String, generation gen: Int) {
        if let old = cache[cacheKey] {
            cachedBytes = max(0, cachedBytes - old.cost)
        }
        let cost = preview.map { $0.image.bytesPerRow * $0.image.height } ?? 0
        clock += 1
        cache[cacheKey] = Entry(preview: preview, isQuick: isQuick, generation: gen, cost: cost, used: clock)
        cachedBytes += cost
        trim()
    }

    private func pump() {
        guard !paused else { return }
        let staleCount = running.filter { !needed($0) }.count
        let fgLimit = pressure.concurrentJobs(min(6, 3 + staleCount))
        for key in order where running.count < fgLimit {
            guard let request = requests[key], running.insert(request.id).inserted else { continue }
            startForeground(key: key, request: request)
        }

        // 前景尚有等待或用户正在滚动/拖拽时，绝不启动后台提清或屏外预热。
        guard requests.isEmpty, !isUserInteracting, pressure.allowsPrefetch else { return }

        let bgLimit = 1
        while runningBackground.count < bgLimit {
            if let upKey = upgradeOrder.first(where: { !runningBackground.contains($0) }),
               let task = upgradeQueue[upKey] {
                runningBackground.insert(upKey)
                synchronize()
                startUpgrade(key: upKey, task: task)
                continue
            }
            if let target = popNextPrefetchTarget() {
                let path = target.folder.standardizedFileURL.path
                let pfKey = "\(generation)|pf|\(path)|\(prefetchSize)"
                guard !runningBackground.contains(pfKey) else { break }
                runningBackground.insert(pfKey)
                synchronize()
                startPrefetch(key: pfKey, target: target, size: prefetchSize,
                              isNetwork: prefetchIsNetwork, expectedGen: generation)
                continue
            }
            break
        }
    }

    private func popNextPrefetchTarget() -> PrefetchTarget? {
        while let candidate = prefetchQueue.popLast() {
            let path = candidate.folder.standardizedFileURL.path
            if let date = candidate.modified {
                if let known = folderDates[path], known != date { continue }
                folderDates[path] = date
            }
            if shouldPrefetch(path: path, size: prefetchSize) { return candidate }
        }
        return nil
    }

    private func sampleChildren(for folder: URL, modified: TimeInterval?, isNetwork: Bool,
                                shouldContinue: () -> Bool) -> (items: [MediaItem]?, didLiveScan: Bool) {
        if usesDefaultScanner, let mod = modified, mod > 0,
           let cached = DirectoryIndexCache.shared.cachedFolderSample(for: folder, directoryModified: mod) {
            return (cached, false)
        }
        guard shouldContinue() else { return (nil, false) }
        if usesDefaultScanner {
            guard let children = try? Self.pictures(in: folder, volume: isNetwork ? .network : .local, shouldContinue: shouldContinue) else {
                return (nil, true)
            }
            guard shouldContinue() else { return (nil, true) }
            if let mod = modified, mod > 0 {
                DirectoryIndexCache.shared.storeFolderSample(children, for: folder, directoryModified: mod)
            }
            return (children, true)
        } else {
            return (try? scan(folder), true)
        }
    }

    private func startForeground(key: String, request: Request) {
        let revision = visibilityRevision
        worker.async { [weak self] in
            guard let self else { return }
            var memory = 0; var hits = 0; var decodes = 0; var didScan = false
            var owedUpgradeItems: [MediaItem] = []
            var producedIsQuick = false

            let preview: Preview? = autoreleasepool {
                guard self.needed(request.id) else { return nil }
                let sampled = self.sampleChildren(for: request.folder,
                                                  modified: request.folderModified, isNetwork: request.isNetwork,
                                                  shouldContinue: { [weak self] in self?.needed(request.id) == true })
                if sampled.didLiveScan { didScan = true }
                guard let children = sampled.items, self.needed(request.id) else { return nil }
                let chosen = Array(children.sorted { Self.rank($0.url.path) < Self.rank($1.url.path) }.prefix(4))
                guard !chosen.isEmpty else { return nil }

                let edge = Self.constituentEdge(for: request.size)
                var images: [CGImage] = []
                images.reserveCapacity(4)

                for item in chosen {
                    guard self.needed(request.id) else { return nil }
                    let stamp = item.version
                    let cacheKey = ThumbnailCache.Key(url: item.url, pixelSize: edge, stamp: stamp)
                    if let hit = ThumbnailMemoryStore.shared.preview(url: item.url, version: stamp, edge: edge) {
                        memory += 1
                        images.append(hit.image)
                        continue
                    }
                    if let hit = self.disk.image(for: cacheKey), !hit.isQuick {
                        hits += 1
                        images.append(hit.image)
                        ThumbnailMemoryStore.shared.store(DecodedPreview(image: hit.image),
                                                          url: item.url, version: stamp, edge: edge)
                        continue
                    }
                    guard self.needed(request.id) else { return nil }

                    // 网络卷首轮优先走 64 KiB EXIF / ~512 KiB RAW 头部快解，避免 4 张 15 MB JPEG 阻塞整屏文件夹拼贴。
                    if self.usesDefaultDecoder, request.isNetwork,
                       let quick = try? ThumbnailDecoder.decodeQuickly(
                           url: item.url, maxPixelSize: edge,
                           readBudget: ThumbnailDecoder.networkReadBudget,
                           minimumEdge: 96, knownFileSize: item.size,
                           shouldContinue: { [weak self] in self?.needed(request.id) == true }
                       ), self.needed(request.id) {
                        decodes += 1
                        if let metadata = quick.metadata { self.disk.storePhotoMetadata(metadata, for: item) }
                        images.append(quick.image)
                        let coversQuadrant = min(quick.image.width, quick.image.height) >= Int(Double(request.size) * 0.9)
                        if quick.source != .embedded || coversQuadrant {
                            let sharp = DecodedPreview(image: quick.image)
                            ThumbnailMemoryStore.shared.store(sharp, url: item.url, version: stamp, edge: edge)
                            if quick.source != .embedded {
                                self.disk.store(.init(url: item.url, pixelSize: edge, image: quick.image,
                                                      stamp: stamp))
                            }
                        } else {
                            producedIsQuick = true
                        }
                        continue
                    }

                    let decoded: DecodedPreview?
                    if self.usesDefaultDecoder {
                        decoded = (try? ThumbnailDecoder.decode(
                            url: item.url, maxPixelSize: edge,
                            readBudget: ThumbnailDecoder.networkReadBudget,
                            satisfies: request.size, knownFileSize: item.size,
                            shouldContinue: { [weak self] in self?.needed(request.id) == true }
                        )).map { DecodedPreview(image: $0.image, metadata: $0.metadata) }
                    } else {
                        decoded = try? self.decode(item.url, edge)
                    }
                    guard let decoded, self.needed(request.id) else { continue }
                    decodes += 1
                    if let metadata = decoded.metadata { self.disk.storePhotoMetadata(metadata, for: item) }
                    images.append(decoded.image)
                    ThumbnailMemoryStore.shared.store(decoded, url: item.url, version: stamp, edge: edge)
                    self.disk.store(.init(url: item.url, pixelSize: edge, image: decoded.image,
                                          stamp: stamp))
                }

                guard self.needed(request.id), !images.isEmpty,
                      let image = Self.compose(images: images, pixelSize: request.size) else { return nil }
                if producedIsQuick { owedUpgradeItems = chosen }
                return Preview(image: image, imageCount: images.count)
            }

            DispatchQueue.main.async {
                self.running.remove(request.id)
                guard self.visibilityRevision == revision else { self.pump(); return }
                self.memoryHits += memory; self.diskHits += hits; self.sourceDecodes += decodes
                if didScan { self.scans += 1 }
                if self.requests[key]?.id == request.id,
                   let current = self.requests.removeValue(forKey: key), current.generation == self.generation {
                    let cacheKey = "\(current.folder.standardizedFileURL.path)|\(current.size)"
                    self.storeEntry(preview, isQuick: producedIsQuick, forKey: cacheKey, generation: self.generation)
                    if producedIsQuick, !owedUpgradeItems.isEmpty {
                        let upKey = "\(self.generation)|up|\(cacheKey)"
                        if self.upgradeQueue[upKey] == nil {
                            self.upgradeQueue[upKey] = UpgradeTask(folder: current.folder, size: current.size,
                                                                   generation: self.generation, items: owedUpgradeItems)
                            self.upgradeOrder.append(upKey)
                        }
                    }
                    current.callbacks.values.forEach { $0(preview) }
                }
                self.order.removeAll { self.requests[$0] == nil }
                self.synchronize()
                self.pump()
            }
        }
    }

    private func startUpgrade(key: String, task: UpgradeTask) {
        backgroundWorker.async { [weak self] in
            guard let self else { return }
            let edge = Self.constituentEdge(for: task.size)
            let upgraded: Preview? = autoreleasepool {
                var images: [CGImage] = []
                images.reserveCapacity(4)
                for item in task.items {
                    guard self.backgroundNeeded(key, expectedGen: task.generation) else { return nil }
                    let stamp = item.version
                    let cacheKey = ThumbnailCache.Key(url: item.url, pixelSize: edge, stamp: stamp)
                    if let hit = ThumbnailMemoryStore.shared.preview(url: item.url, version: stamp, edge: edge) {
                        images.append(hit.image); continue
                    }
                    if let hit = self.disk.image(for: cacheKey), !hit.isQuick {
                        images.append(hit.image)
                        ThumbnailMemoryStore.shared.store(DecodedPreview(image: hit.image),
                                                          url: item.url, version: stamp, edge: edge)
                        continue
                    }
                    guard let res = try? ThumbnailDecoder.decode(
                        url: item.url, maxPixelSize: edge,
                        readBudget: ThumbnailDecoder.networkReadBudget,
                        satisfies: task.size, knownFileSize: item.size,
                        shouldContinue: { [weak self] in
                            self?.backgroundNeeded(key, expectedGen: task.generation) == true
                        }
                    ), self.backgroundNeeded(key, expectedGen: task.generation) else { return nil }
                    if let metadata = res.metadata { self.disk.storePhotoMetadata(metadata, for: item) }
                    let sharp = DecodedPreview(image: res.image)
                    images.append(res.image)
                    ThumbnailMemoryStore.shared.store(sharp, url: item.url, version: stamp, edge: edge)
                    self.disk.store(.init(url: item.url, pixelSize: edge, image: res.image,
                                          stamp: stamp))
                }
                guard self.backgroundNeeded(key, expectedGen: task.generation),
                      let composed = Self.compose(images: images, pixelSize: task.size) else { return nil }
                return Preview(image: composed, imageCount: images.count)
            }
            DispatchQueue.main.async {
                let remainedNeeded = self.backgroundNeeded(key, expectedGen: task.generation)
                self.runningBackground.remove(key)
                if self.invalidatedBackground.remove(key) != nil { self.pump(); return }
                if let upgraded, remainedNeeded, task.generation == self.generation {
                    self.upgradeQueue.removeValue(forKey: key)
                    self.upgradeOrder.removeAll { $0 == key }
                    let cacheKey = "\(task.folder.standardizedFileURL.path)|\(task.size)"
                    self.storeEntry(upgraded, isQuick: false, forKey: cacheKey, generation: self.generation)
                    self.onUpgrade?(task.folder, task.size, upgraded)
                } else if !remainedNeeded, task.generation == self.generation {
                    // 被用户滚动短暂抢占：留在队尾等停手后续接提清。
                } else {
                    self.upgradeQueue.removeValue(forKey: key)
                    self.upgradeOrder.removeAll { $0 == key }
                }
                self.synchronize()
                self.pump()
            }
        }
    }

    private func startPrefetch(key: String, target: PrefetchTarget, size: Int,
                               isNetwork: Bool, expectedGen: Int) {
        let revision = prefetchRevision
        backgroundWorker.async { [weak self] in
            guard let self else { return }
            var owedUpgradeItems: [MediaItem] = []
            var producedIsQuick = false
            var completed = false

            // 读取失败（无权限、目录离线）与交互抢占必须分开，避免失败任务堵住唯一的后台名额。
            var interrupted = false
            func shouldContinue() -> Bool {
                if interrupted || !self.backgroundNeeded(key, expectedGen: expectedGen) {
                    interrupted = true
                    return false
                }
                return true
            }

            let preview: Preview? = autoreleasepool {
                guard shouldContinue() else { return nil }
                let sampled = self.sampleChildren(
                    for: target.folder, modified: target.modified, isNetwork: isNetwork,
                    shouldContinue: shouldContinue
                )
                guard let children = sampled.items,
                      shouldContinue() else { return nil }
                let chosen = Array(children.sorted { Self.rank($0.url.path) < Self.rank($1.url.path) }.prefix(4))
                if chosen.isEmpty {
                    completed = true
                    return nil
                }
                let edge = Self.constituentEdge(for: size)
                var images: [CGImage] = []
                for item in chosen {
                    guard shouldContinue() else { return nil }
                    let stamp = item.version
                    let cacheKey = ThumbnailCache.Key(url: item.url, pixelSize: edge, stamp: stamp)
                    if let hit = ThumbnailMemoryStore.shared.preview(url: item.url, version: stamp, edge: edge) {
                        images.append(hit.image); continue
                    }
                    if let hit = self.disk.image(for: cacheKey), !hit.isQuick {
                        images.append(hit.image)
                        ThumbnailMemoryStore.shared.store(DecodedPreview(image: hit.image),
                                                          url: item.url, version: stamp, edge: edge)
                        continue
                    }
                    if self.usesDefaultDecoder, isNetwork,
                       let quick = try? ThumbnailDecoder.decodeQuickly(
                           url: item.url, maxPixelSize: edge,
                           readBudget: ThumbnailDecoder.networkReadBudget,
                           minimumEdge: 96, knownFileSize: item.size,
                           shouldContinue: shouldContinue
                       ), shouldContinue() {
                        if let metadata = quick.metadata { self.disk.storePhotoMetadata(metadata, for: item) }
                        images.append(quick.image)
                        let covers = min(quick.image.width, quick.image.height) >= Int(Double(size) * 0.9)
                        if quick.source != .embedded || covers {
                            ThumbnailMemoryStore.shared.store(DecodedPreview(image: quick.image),
                                                              url: item.url, version: stamp, edge: edge)
                            if quick.source != .embedded {
                                self.disk.store(.init(url: item.url, pixelSize: edge, image: quick.image,
                                                      stamp: stamp))
                            }
                        } else {
                            producedIsQuick = true
                        }
                        continue
                    }
                    if self.usesDefaultDecoder,
                       let res = try? ThumbnailDecoder.decode(
                           url: item.url, maxPixelSize: edge,
                           readBudget: ThumbnailDecoder.networkReadBudget,
                           satisfies: size, knownFileSize: item.size,
                           shouldContinue: shouldContinue
                       ), shouldContinue() {
                        if let metadata = res.metadata { self.disk.storePhotoMetadata(metadata, for: item) }
                        images.append(res.image)
                        ThumbnailMemoryStore.shared.store(DecodedPreview(image: res.image),
                                                          url: item.url, version: stamp, edge: edge)
                        self.disk.store(.init(url: item.url, pixelSize: edge, image: res.image,
                                              stamp: stamp))
                    }
                }
                guard shouldContinue() else { return nil }
                completed = true
                guard !images.isEmpty, let composed = Self.compose(images: images, pixelSize: size) else {
                    return nil
                }
                if producedIsQuick { owedUpgradeItems = chosen }
                return Preview(image: composed, imageCount: images.count)
            }

            DispatchQueue.main.async {
                let remainedNeeded = self.backgroundNeeded(key, expectedGen: expectedGen)
                self.runningBackground.remove(key)
                if self.invalidatedBackground.remove(key) != nil { self.pump(); return }
                if completed, remainedNeeded, expectedGen == self.generation {
                    let path = target.folder.standardizedFileURL.path
                    let cacheKey = "\(path)|\(size)"
                    if self.shouldPrefetch(path: path, size: size) {
                        self.storeEntry(preview, isQuick: producedIsQuick, forKey: cacheKey, generation: self.generation)
                        if producedIsQuick, !owedUpgradeItems.isEmpty {
                            let upKey = "\(self.generation)|up|\(cacheKey)"
                            if self.upgradeQueue[upKey] == nil {
                                self.upgradeQueue[upKey] = UpgradeTask(folder: target.folder, size: size,
                                                                       generation: self.generation, items: owedUpgradeItems)
                                self.upgradeOrder.append(upKey)
                            }
                        }
                    }
                } else if expectedGen == self.generation, revision == self.prefetchRevision,
                          interrupted || (completed && !remainedNeeded) {
                    // 若视口已提交新队列，不再把旧目标插回去。
                    self.prefetchQueue.append(target)
                }
                self.synchronize()
                self.pump()
            }
        }
    }

    /// Stop after up to eight still-image entries, without recursively scanning descendants.
    ///
    /// 在 `RAW + JPG` 双格式目录里，同一批 `getattrlistbulk` 取前 16 个候选，
    /// 如果里面已经有够用的普通静态图（`.image`），优先拿普通图做拼贴（首轮仅读 64 KiB EXIF 头）；
    /// 纯 RAW 目录照旧取 RAW，并由 `RawPreviewExtractor` 只读 ~512 KiB 内嵌预览完成合成。
    static func pictures(in folder: URL, volume: VolumeKind = .unknown, shouldContinue: () -> Bool = { true }) throws -> [MediaItem] {
        let sampled = try MediaEnumerator.sample(folder, count: 16, volume: volume, shouldContinue: shouldContinue)
        let regularImages = sampled.filter { $0.kind == .image }
        if regularImages.count >= 4 {
            return Array(regularImages.prefix(8))
        }
        return Array(sampled.prefix(8))
    }

    private static func rank(_ path: String) -> UInt64 {
        path.utf8.reduce(14695981039346656037) { ($0 ^ UInt64($1)) &* 1099511628211 }
    }

    static func compose(images: [CGImage], pixelSize: Int) -> CGImage? {
        guard !images.isEmpty else { return nil }
        let side = pixelSize * 2
        guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        for slot in 0..<4 {
            let image = images[slot % images.count]
            let rect = CGRect(x: (slot % 2) * pixelSize, y: (slot / 2) * pixelSize, width: pixelSize, height: pixelSize)
            context.saveGState(); context.clip(to: rect)
            context.draw(image, in: filled(image, into: rect)); context.restoreGState()
        }
        return context.makeImage()
    }

    static func filled(_ image: CGImage, into frame: CGRect) -> CGRect {
        let scale = max(frame.width / CGFloat(image.width), frame.height / CGFloat(image.height))
        let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        return CGRect(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2, width: size.width, height: size.height)
    }

    private func trim() {
        guard cachedBytes > memoryBudget || cache.count > 384 else { return }
        for (key, entry) in cache.sorted(by: { $0.value.used < $1.value.used }) {
            guard cachedBytes > memoryBudget || cache.count > 384 else { break }
            cachedBytes = max(0, cachedBytes - entry.cost)
            cache.removeValue(forKey: key)
        }
    }
}
