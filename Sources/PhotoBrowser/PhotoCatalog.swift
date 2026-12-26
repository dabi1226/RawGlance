import Foundation
import PhotoBrowserCore

/// 各组之间取交集，组内取并集。空字符串是已补读后确认缺失的属性。
struct PhotoFilters: Equatable {
    var extensions = Set<String>()
    var cameras = Set<String>()
    var lenses = Set<String>()
    var dates = Set<String>()

    var hasMetadata: Bool { !cameras.isEmpty || !lenses.isEmpty || !dates.isEmpty }
    var isEmpty: Bool { extensions.isEmpty && !hasMetadata }
    var count: Int { extensions.count + cameras.count + lenses.count + dates.count }

    func matches(_ info: PhotoMetadata?) -> Bool {
        if !hasMetadata { return true }
        guard let info else { return false }
        func includes(_ values: Set<String>, _ value: String?) -> Bool {
            if values.isEmpty { return true }
            if let value { return values.contains(value) }
            return info.inspected && values.contains("")
        }
        return includes(cameras, info.camera) && includes(lenses, info.lens) && includes(dates, info.date)
    }
}

/// 当前目录的拍摄信息视图。缓存跨目录复用，这里只保留当前文件版本，索引与排序无关。
final class PhotoCatalog {
    struct Files {
        let items: [MediaItem]
        let positions: [URL: Int]
        let photoCount: Int
        let liveCatalog: LivePhotoCatalog

        init(_ all: [MediaItem]) {
            var positions = [URL: Int]()
            var count = 0
            for (index, item) in all.enumerated() where item.canHavePhotoMetadata {
                positions[item.url] = index
                if item.isPhoto { count += 1 }
            }
            self.items = all
            liveCatalog = LivePhotoCatalog(all)
            self.positions = positions
            self.photoCount = count
        }

        func contains(_ item: MediaItem) -> Bool {
            guard let i = positions[item.url] else { return false }
            return items[i].size == item.size && items[i].modifiedInterval == item.modifiedInterval
        }
    }

    struct Counts {
        var cameras = [String: Int]()
        var lenses = [String: Int]()
        var dates = [String: Int]()
        var complete = 0
        var livePhotos = [String: Int]()
        var liveMovies = [String: [URL: MediaItem]]()
        var inspectedMovies = 0

        mutating func add(_ info: PhotoMetadata, item: MediaItem, by delta: Int) {
            let liveID = LivePhotoCatalog.identifier(info.liveID)
            let isMovie = item.kind == .video && item.url.pathExtension.lowercased() == "mov"
            if isMovie && (info.inspected || liveID != nil) { inspectedMovies += delta }
            if let id = liveID {
                if LivePhotoCatalog.supports(item) {
                    livePhotos[id, default: 0] += delta
                    if livePhotos[id] == 0 { livePhotos[id] = nil }
                } else if isMovie {
                    if delta > 0 { liveMovies[id, default: [:]][item.url] = item }
                    else { liveMovies[id]?[item.url] = nil }
                    if liveMovies[id]?.isEmpty == true { liveMovies[id] = nil }
                }
            }
            guard item.isPhoto else { return }
            func change(_ counts: inout [String: Int], _ value: String?) {
                guard let key = value ?? (info.inspected ? "" : nil) else { return }
                counts[key, default: 0] += delta
                if counts[key] == 0 { counts[key] = nil }
            }
            change(&cameras, info.camera)
            change(&lenses, info.lens)
            change(&dates, info.date)
            if !info.needsInspection { complete += delta }
        }
    }

    struct Progress: Equatable {
        var processed = 0
        var total = 0
        var failed = 0
    }

    private final class Job {
        private let lock = NSLock()
        private var stopped = false
        var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
        func cancel() { lock.lock(); stopped = true; lock.unlock() }
    }

    typealias Reader = ([MediaItem], @escaping () -> Bool) throws -> [(MediaItem, PhotoMetadata)]
    private let reader: Reader
    private let cache: ThumbnailCache
    private let reading = DispatchQueue(label: "RawGlance.readMissingMetadata", qos: .utility)
    private let loading = DispatchQueue(label: "RawGlance.cachedMetadata", qos: .userInitiated)
    private var observers: [NSObjectProtocol] = []
    private var directory: URL?
    private var files = Files([])
    var liveCatalog: LivePhotoCatalog { files.liveCatalog }

    // Keep the bit set across inspection batches until the session publishes the result.
    var activeFilters = PhotoFilters()
    private var membershipChanged = false
    func takeMembershipChange() -> Bool {
        defer { membershipChanged = false }
        return membershipChanged
    }
    private var values = [URL: PhotoMetadata]()
    private var job: Job?
    private var cacheRead: Job?
    private var deferredRead = false
    private(set) var liveRevision = 0
    private(set) var message: String?
    private var dismissMessage: DispatchWorkItem?
    private var nextUpdate: DispatchWorkItem?
    private(set) var revision = 0
    private(set) var counts = Counts()
    private(set) var progress: Progress?
    private(set) var loadingCache = false
    private(set) var failure: String?
    var pendingCount: Int { max(0, files.photoCount - counts.complete) }
    var onChange: (() -> Void)?

    init(cache: ThumbnailCache, reader: @escaping Reader = PhotoMetadataInspector.read) {
        self.cache = cache
        self.reader = reader
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: ThumbnailCache.photoMetadataDidChange, object: nil, queue: .main) {
            [weak self] note in
            guard let self, note.object as? ThumbnailCache === self.cache,
                  let updates = note.userInfo?["updates"] as? [(MediaItem, PhotoMetadata)] else { return }
            var changed = false
            for (item, info) in updates where self.files.contains(item) {
                if self.apply(info, to: item) { changed = true }
            }
            if changed { self.scheduleUpdate() }
        })
        observers.append(center.addObserver(forName: ThumbnailCache.photoMetadataDidClear, object: nil, queue: .main) {
            [weak self] note in
            guard let self, note.object as? ThumbnailCache === self.cache else { return }
            if let root = note.userInfo?["directory"] as? URL, let path = self.directory?.standardizedFileURL.path {
                let prefix = root.standardizedFileURL.path
                guard prefix == "/" || path == prefix || path.hasPrefix(prefix + "/") else { return }
            }
            self.reset()
            self.onChange?()
        })
    }

    deinit {
        cacheRead?.cancel()
        job?.cancel()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    private func reset() {
        revision &+= 1
        liveRevision &+= 1
        membershipChanged = true
        deferredRead = false
        cacheRead?.cancel()
        cacheRead = nil
        message = nil
        dismissMessage?.cancel()
        job?.cancel()
        job = nil
        nextUpdate?.cancel()
        nextUpdate = nil
        loadingCache = false
        progress = nil
        failure = nil
        counts = Counts()
        values.removeAll(keepingCapacity: false)
    }

    func replace(with next: Files, directory: URL?, provisional: Bool = false) {
        let sameFolder = self.directory == directory
        let changed = !sameFolder || files.items != next.items
        if changed {
            let prior = files
            let known = values
            reset()
            files = next
            self.directory = directory
            // 同一目录变更时保留版本未变的摘要。避免选中的照片短暂消失又跳回第一张。
            if sameFolder && !next.positions.isEmpty {
                for (url, info) in known {
                    guard let i = prior.positions[url], next.contains(prior.items[i]) else { continue }
                    _ = apply(info, to: prior.items[i])
                }
            }
        }
        guard !provisional else { deferredRead = true; return }
        guard (changed || deferredRead), !next.positions.isEmpty else { return }
        deferredRead = false
        let read = Job()
        cacheRead?.cancel()
        cacheRead = read
        loadingCache = true
        loading.async { [weak self, cache] in
            // 只对最终清单查本机索引。切换目录后，旧查询最多执行完当前小批。
            guard !read.cancelled else { return }
            let cached = cache.photoMetadata(for: next.items, shouldContinue: { !read.cancelled })
            guard !read.cancelled else { return }
            var totals = Counts()
            for (url, info) in cached {
                if let i = next.positions[url] { totals.add(info, item: next.items[i], by: 1) }
            }
            DispatchQueue.main.async {
                guard let self, self.cacheRead === read, !read.cancelled else { return }
                self.cacheRead = nil
                // 等待查询期间到达的缩略图可能比先前的缓存更新。
                let arrived = self.values
                self.values = cached
                self.counts = totals
                self.liveRevision &+= 1
                self.membershipChanged = true
                for (url, info) in arrived where cached[url] != info {
                    if let i = next.positions[url] { _ = self.apply(info, to: next.items[i]) }
                }
                self.loadingCache = false
                self.onChange?()
            }
        }
    }

    func isLiveComponent(_ item: MediaItem) -> Bool {
        guard !counts.liveMovies.isEmpty, let id = LivePhotoCatalog.identifier(metadata(for: item)?.liveID),
              counts.liveMovies[id] != nil, counts.livePhotos[id] != nil else { return false }
        return LivePhotoCatalog.supports(item) || (item.kind == .video && item.url.pathExtension.lowercased() == "mov")
    }

    func metadata(for item: MediaItem) -> PhotoMetadata? {
        guard files.contains(item) else { return nil }
        return values[item.url]
    }

    func matches(_ item: MediaItem, filters: PhotoFilters) -> Bool {
        item.isDirectory || (item.isPhoto && filters.matches(values[item.url]))
    }

    func merge(_ info: PhotoMetadata, for item: MediaItem) {
        guard files.contains(item), apply(info, to: item) else { return }
        cache.storePhotoMetadata(info, for: item)
        scheduleUpdate()
    }

    private func apply(_ info: PhotoMetadata, to item: MediaItem) -> Bool {
        let old = values[item.url]
        let merged = old?.merging(info) ?? info
        guard old != merged else { return false }
        values[item.url] = merged
        if let old { counts.add(old, item: item, by: -1) }
        counts.add(merged, item: item, by: 1)
        if old?.liveID != merged.liveID || (item.kind == .video && old?.inspected != merged.inspected) {
            liveRevision &+= 1
        }
        if item.isPhoto, activeFilters.hasMetadata, !membershipChanged,
           activeFilters.matches(old) != activeFilters.matches(merged) {
            membershipChanged = true
        }
        return true
    }

    private func scheduleUpdate() {
        guard nextUpdate == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            self?.nextUpdate = nil
            self?.onChange?()
        }
        nextUpdate = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: item)
    }

    private func notify(_ text: String) {
        message = text
        dismissMessage?.cancel()
        let dismiss = DispatchWorkItem { [weak self] in
            self?.message = nil
            self?.onChange?()
        }
        dismissMessage = dismiss
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: dismiss)
    }

    func cancelInspection() {
        guard let job else { return }
        job.cancel()
        notify(L("已取消补读"))
        self.job = nil
        progress = nil
        failure = nil
        onChange?()
    }

    func inspectMissing() {
        guard job == nil, !loadingCache, pendingCount > 0 else { return }
        let todo = files.items.filter { $0.isPhoto && (values[$0.url]?.needsInspection ?? true) }
        guard !todo.isEmpty else { return }
        let job = Job()
        self.job = job
        failure = nil
        message = nil
        dismissMessage?.cancel()
        progress = Progress(total: todo.count)
        onChange?()
        inspect(todo[...], job: job)
    }

    /// 一次只有一批在途；切换目录或取消立即停止后续批次，已成功的部分照常复用。
    private func inspect(_ remaining: ArraySlice<MediaItem>, job: Job) {
        guard self.job === job else { return }
        guard !remaining.isEmpty else {
            if let failed = progress?.failed, failed > 0 {
                failure = L("%@ 个文件未能读取", String(failed))
            } else { notify(L("补读完成")) }
            self.job = nil
            progress = nil
            onChange?()
            return
        }
        let part = remaining.prefix(PhotoMetadataInspector.batchSize)
        let batch = part.filter { values[$0.url]?.needsInspection ?? true }
        reading.async { [weak self, reader, cache] in
            guard !job.cancelled else { return }
            do {
                let rows = try reader(batch) { job.cancelled }
                guard !job.cancelled else { return }
                if !rows.isEmpty { cache.mergePhotoMetadata(rows) }
                DispatchQueue.main.async {
                    guard let self, self.job === job else { return }
                    for (item, info) in rows where self.files.contains(item) {
                        _ = self.apply(info, to: item)
                    }
                    self.progress?.processed += part.count
                    self.progress?.failed += max(0, batch.count - rows.count)
                    self.scheduleUpdate()
                    self.inspect(remaining.dropFirst(part.count), job: job)
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self, self.job === job else { return }
                    self.job = nil
                    self.progress = nil
                    self.failure = L("补读失败：%@", error.localizedDescription)
                    self.onChange?()
                }
            }
        }
    }
}
