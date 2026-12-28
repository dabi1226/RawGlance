import AppKit
import PhotoBrowserCore

/// List and grid browse a directory. Single is a temporary presentation of
/// the current selection and is intentionally absent from the view picker.
enum ViewMode: Int, CaseIterable {
    case list, grid, single
    static let browsingModes: [ViewMode] = [.list, .grid]
    var title: String {
        switch self {
        case .list: return L("列表")
        case .grid: return L("缩略图")
        case .single: return L("大图")
        }
    }
    var symbol: String {
        switch self {
        case .list: return "list.bullet"
        case .grid: return "square.grid.2x2"
        case .single: return "photo"
        }
    }
    var isWall: Bool { self == .grid }
}

enum SortKey: Int, CaseIterable {
    case name, dateModified, dateCreated, size, kind
    var title: String {
        switch self {
        case .name: return L("名称")
        case .dateModified: return L("修改日期")
        case .dateCreated: return L("创建日期")
        case .size: return L("大小")
        case .kind: return L("种类")
        }
    }
    var shortTitle: String {
        switch self {
        case .name: return L("名称")
        case .dateModified: return L("修改")
        case .dateCreated: return L("创建")
        case .size: return L("大小")
        case .kind: return L("种类")
        }
    }
    var ascendingByDefault: Bool {
        switch self {
        case .name, .kind: return true
        case .dateModified, .dateCreated, .size: return false
        }
    }
}

/// Everything the window shows, in one main-thread-confined object.
///
/// Every navigation reads the filesystem; refresh preserves the current in-memory selection.
/// Obsolete scans cannot publish into a newer directory.
///
/// Selection is carried by **URL**, never by row index: the listing is re-sorted and re-filtered
/// constantly, and an index that survives one of those operations points at a different file.
final class BrowserSession {
    private(set) var directory: URL?
    private(set) var items: [MediaItem] = [] {
        didSet { cachedDisplayable = nil }
    }
    /// 翻页、导航按钮和大图预读共用同一份索引。只在本清单真正需要翻页时构建。
    private var cachedDisplayable: IndexSet?
    var displayableIndices: IndexSet {
        if let cachedDisplayable { return cachedDisplayable }
        var indexes = IndexSet()
        for index in items.indices where items[index].isDisplayable { indexes.insert(index) }
        cachedDisplayable = indexes
        return indexes
    }
    private(set) var selection = IndexSet()
    private(set) var volume: VolumeKind = .unknown
    private(set) var isLoading = false
    private(set) var loadError: String?

    /// Ordering and filtering. Assigning any of these re-sorts and keeps the selected photo.
    private var suppressSortObserver = false
    var sortKey: SortKey = .name { didSet { if !suppressSortObserver { resort() } } }
    var ascending = true { didSet { if !suppressSortObserver { resort() } } }
    let photoCatalog: PhotoCatalog
    private let fileOperations: FileOperations
    var onEditCommitted: ((String, FileOperations.Reversal) -> Void)?
    private var sortedCandidates: [MediaItem] = []
    var onMetadataChange: (() -> Void)?
    var catalogRevision: Int { photoCatalog.revision }

    init(cache: ThumbnailCache = .shared, fileOperations: FileOperations = .shared,
         metadataReader: @escaping PhotoCatalog.Reader = PhotoMetadataInspector.read) {
        self.fileOperations = fileOperations
        photoCatalog = PhotoCatalog(cache: cache, reader: metadataReader)
        photoCatalog.onChange = { [weak self] in
            guard let self else { return }
            // 补读分批更新进度和菜单，完成或取消后一次性刷新墙，不反复重排。
            if self.filters.hasMetadata && self.photoCatalog.progress == nil && self.photoCatalog.takeMembershipChange() {
                self.refilter(metadataUpdate: true)
            }
            self.onMetadataChange?()
        }
    }

    func metadata(for item: MediaItem) -> PhotoMetadata? { photoCatalog.metadata(for: item) }
    func mergeMetadata(_ info: PhotoMetadata, for item: MediaItem) { photoCatalog.merge(info, for: item) }

    var filters = PhotoFilters() {
        didSet {
            filters.extensions = Set(filters.extensions.map { $0.lowercased() })
            guard filters != oldValue else { return }
            photoCatalog.activeFilters = filters
            if !filters.isEmpty {
                selection = IndexSet(selection.filter { item(at: $0)?.isDirectory == false })
            }
            refilter(reorder: filters.extensions != oldValue.extensions)
        }
    }

    var selectedExtensions: Set<String> {
        get { filters.extensions }
        set { filters.extensions = newValue }
    }
    var availableExtensions: [(suffix: String, count: Int)] { listing.availableExtensions }

    static func extensionTitle(_ suffix: String) -> String {
        suffix.isEmpty ? L("无后缀") : suffix.uppercased()
    }

    private var searchQuery = ""
    var searchText: String {
        get { searchQuery }
        set {
            guard searchQuery != newValue else { return }
            searchQuery = newValue
            refilter(reorder: true)
        }
    }

    var onWillFilter: (() -> Void)?
    var onChange: (() -> Void)?
    enum StatusKind { case opening, directory, directoryDone, busy, cancelling, metadata, notice, zoom, error }
    var onStatus: ((String, StatusKind) -> Void)?

    private let scanQueue = DispatchQueue(label: "PhotoBrowser.enumerate", qos: .userInitiated, attributes: .concurrent)
    private let tokenLock = NSLock()
    private var scanToken = 0
    private var activeScans = 0
    private var rescanAfterLoading = false
    private(set) var browsingSuspended = false
    private var rescanOnResume = false
    private var pendingScan: (url: URL, token: Int, trustingCache: Bool, forceRescan: Bool)?
    private let addressQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "PhotoBrowser.address"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 2
        return queue
    }()
    private var addressToken = 0
    private var checkingAddress = false
    /// 保存完整清单与后缀索引。切换排序、选择、搜索与筛选都复用这一份统计。
    private var listing = Listing([])
    private func setListing(_ next: Listing, removing dropped: [MediaItem]? = nil) {
        listing = next
        photoCatalog.replace(with: next.files, directory: directory, provisional: isLoading, removing: dropped)
    }
    private var pendingRename: (source: MediaItem, destination: URL)?

    // MARK: - The current photo

    /// File actions always refer to the actual selection, including folders.
    var current: MediaItem? { selection.first.flatMap { item(at: $0) } }
    private(set) var listingRevision = 0
    private var replacementRows: IndexSet?

    /// 只有连续两次发布且每一行仍是原路径时，视图才能跳过重排。
    func replacements(since revision: Int) -> IndexSet? {
        guard revision >= 0, listingRevision == revision + 1 else { return nil }
        return replacementRows
    }

    private func changedVersions(in next: [MediaItem]) -> IndexSet? {
        guard items.count == next.count else { return nil }
        var changes = IndexSet()
        for index in items.indices where items[index] != next[index] {
            guard items[index].url == next[index].url,
                  items[index].isDirectory == next[index].isDirectory else { return nil }
            changes.insert(index)
        }
        return changes
    }
    /// 目录未筛选前的总条目数，用于在开启后缀筛选或搜索时显示「当前 / 总计」。
    var totalUnfilteredCount: Int { listing.items.count }
    var unfilteredItems: [MediaItem] { listing.items }

    var currentURL: URL? { current?.url }
    func item(at index: Int) -> MediaItem? { items.indices.contains(index) ? items[index] : nil }
    func index(of url: URL) -> Int? {
        if let index = selection.first, item(at: index)?.url == url { return index }
        return items.firstIndex { $0.url == url }
    }
    var selectedItems: [MediaItem] { selection.compactMap { items.indices.contains($0) ? items[$0] : nil } }

    // MARK: - Loading

    private func nextScanToken() -> Int {
        rescanAfterLoading = false
        tokenLock.lock(); defer { tokenLock.unlock() }
        scanToken += 1
        return scanToken
    }

    private func isScanCurrent(_ token: Int) -> Bool {
        tokenLock.lock(); defer { tokenLock.unlock() }
        return scanToken == token
    }

    func load(_ url: URL) {
        cancelAddressCheck()
        let token = nextScanToken()
        directory = url
        pendingRename = nil
        selection = IndexSet()
        // 网络目录缓存先行（SWR）：本机内存已有清单时直接毫秒级铺上屏并开始取本机缩略图，
        // 超过保鲜期的部分交给后台静默核实 mtime，不再先清空成白墙干等 SMB 往返。
        // 大目录的后缀统计和排序跟随下方的后台扫描队列，即使命中内存清单也不占用主线程。
        if let snapshot = DirectoryIndexCache.shared.memorySnapshot(for: url), snapshot.items.count <= 2048 {
            if snapshot.isFresh {
                pendingScan = nil
                isLoading = false
                loadError = nil
                volume = snapshot.volume
                apply(snapshot.items)
                onStatus?("", .directoryDone)
                onChange?()
                return
            } else if snapshot.volume == .network {
                volume = snapshot.volume
                apply(snapshot.items)
                beginScan(url, token: token, trustingCache: true)
                return
            }
        }
        volume = .unknown
        apply([])
        beginScan(url, token: token, trustingCache: true)
    }

    /// A typed destination replaces the current directory only after it can be read.
    func loadAddress(_ url: URL, openingFiles: Bool = false, completion: @escaping (Result<Void, Error>) -> Void) {
        cancelAddressCheck()
        checkingAddress = true
        let token = addressToken
        let changingDirectory = directory?.path != url.path
        let priorSelection = selection
        let priorOrder = listingOrder()
        let priorFilters = filters
        let order = listingOrder(searchText: changingDirectory || openingFiles ? "" : searchText)
        let check = BlockOperation()
        check.addExecutionBlock { [weak self, weak check] in
            let result = Result {
                try Self.readDirectory(url, order: order, trustingCache: false, forceRescan: openingFiles,
                                       verifyCachedAccess: true,
                                       shouldContinue: { check?.isCancelled == false })
            }
            DispatchQueue.main.async {
                guard let self, self.checkingAddress, self.addressToken == token else { return }
                self.checkingAddress = false
                if openingFiles && (self.selection != priorSelection || self.listingOrder() != priorOrder ||
                                    self.filters != priorFilters) {
                    completion(.failure(CancellationError()))
                    return
                }
                switch result {
                case .success(let contents):
                    _ = self.nextScanToken()
                    self.pendingScan = nil
                    self.isLoading = false
                    self.directory = url
                    if changingDirectory || openingFiles {
                        self.pendingRename = nil
                        self.selection = []
                        self.searchQuery = ""
                    }
                    self.accept(contents)
                    completion(.success(()))
                    self.onChange?()
                case .failure(let error):
                    completion(.failure(error))
                }
            }
        }
        addressQueue.addOperation(check)
    }

    @discardableResult
    func cancelAddressCheck() -> Bool {
        guard checkingAddress else { return false }
        checkingAddress = false
        addressToken += 1
        addressQueue.cancelAllOperations()
        return true
    }

    /// Closing just the window keeps the current model and file history, but
    /// no further scans should run until it can display their results again.
    func suspendBrowsing() {
        guard !browsingSuspended else { return }
        browsingSuspended = true
        cancelAddressCheck()
        photoCatalog.cancelInspection()
        if isLoading {
            _ = nextScanToken()
            pendingScan = nil
            isLoading = false
            rescanOnResume = true
        }
    }

    func resumeBrowsing() {
        guard browsingSuspended else { return }
        browsingSuspended = false
        let force = rescanOnResume
        rescanOnResume = false
        if directory != nil { refresh(trustingCache: false, forceRescan: force) }
        else { onChange?() }
    }

    /// 收到这一层的实际写入事件时，目录时间和少量抽样都不足以排除原地改写。
    /// 不打断正在读取的慢目录。一批事件合并为一次后续重扫，切换目录自动作废。
    func directoryDidChange() {
        guard let directory, !rescanAfterLoading else { return }
        DirectoryIndexCache.shared.invalidateDirectory(directory)
        if isLoading { rescanAfterLoading = true }
        else { refresh(forceRescan: true) }
    }

    /// 切回应用只需跳过保鲜期再核对目录；已知写入或手动重新读取则完整枚举。
    func refresh(trustingCache: Bool = true, forceRescan: Bool = false) {
        guard let directory, forceRescan || !isLoading else { return }
        guard !browsingSuspended else {
            rescanOnResume = rescanOnResume || forceRescan
            return
        }
        let token = nextScanToken()
        beginScan(directory, token: token, trustingCache: trustingCache && !forceRescan, forceRescan: forceRescan)
    }

    private func beginScan(_ url: URL, token: Int, trustingCache: Bool, forceRescan: Bool = false) {
        isLoading = true; loadError = nil
        pendingScan = (url, token, trustingCache, forceRescan)
        onStatus?(items.isEmpty ? L("正在读取目录…") : L("正在后台核实目录…"), .directory)
        onChange?()
        dispatchScan()
    }

    private func dispatchScan() {
        // A stuck old source cannot consume the current source's only worker. Repeated
        // navigation replaces the pending URL, instead of queuing one scan per click.
        guard activeScans < 2, let request = pendingScan else { return }
        pendingScan = nil; activeScans += 1
        let order = listingOrder()
        // 现有清单可能已经包含用户选中的第几千张照片。重扫中不把它退回到首屏那一批。
        let needsInitialListing = listing.items.isEmpty
        scanQueue.async { [weak self] in
            var publishPartial = needsInitialListing
            // 冷启动首次进曾访问过的网络目录（内存还没装入，但本机 SSD 有 plist）：
            // 先在 <1ms 内从本机 SSD 读出快照送上屏，再去跑 SMB 目录 mtime 校验。
            if needsInitialListing, request.trustingCache,
               let self, self.isScanCurrent(request.token),
               let snapshot = DirectoryIndexCache.shared.localSnapshot(for: request.url),
               !snapshot.isFresh, snapshot.volume == .network {
                // 旧快照覆盖整个目录。后来的首批数据只含少数条目，不能把用户刚选的照片挤掉。
                publishPartial = false
                let preview = Listing(snapshot.items, order: order)
                let previewVisible = order.visibleItems(from: preview)
                DispatchQueue.main.async {
                    guard self.isScanCurrent(request.token), self.isLoading, self.items.isEmpty else { return }
                    self.volume = snapshot.volume
                    self.install(preview, orderedBy: order, visible: previewVisible)
                    self.onStatus?(L("已显示缓存清单 · 正在后台核实…"), .directory)
                    self.onChange?()
                }
            }

            let result = Result {
                try Self.readDirectory(
                    request.url,
                    order: order,
                    trustingCache: request.trustingCache,
                    forceRescan: request.forceRescan,
                    shouldContinue: { [weak self] in self?.isScanCurrent(request.token) == true },
                    onPartial: { [weak self] partialItems, volume in
                        guard publishPartial, let self, self.isScanCurrent(request.token) else { return }
                        let partial = Listing(partialItems, order: order)
                        let partialVisible = order.visibleItems(from: partial)
                        DispatchQueue.main.async {
                            guard self.isScanCurrent(request.token), self.isLoading else { return }
                            self.volume = volume
                            self.install(partial, orderedBy: order, visible: partialVisible)
                            self.onStatus?(L("正在读取目录（已发现 %@ 个项目）…", String(partialItems.count)), .directory)
                            self.onChange?()
                        }
                    }
                )
            }
            let failedVolume: VolumeKind
            if case .failure(let error) = result, !(error is CancellationError),
               self?.isScanCurrent(request.token) == true { failedVolume = VolumeKind.of(request.url) }
            else { failedVolume = .unknown }
            DispatchQueue.main.async {
                guard let self else { return }
                self.activeScans -= 1
                if self.isScanCurrent(request.token) {
                    self.isLoading = false
                    switch result {
                    case .success(let contents):
                        self.accept(contents, store: !self.rescanAfterLoading)
                    case .failure(let error):
                        if !(error is CancellationError) {
                            self.volume = failedVolume
                            self.apply([])
                            self.loadError = error.localizedDescription
                            self.onStatus?(L("目录不可用：") + error.localizedDescription, .error)
                        }
                    }
                    if self.rescanAfterLoading {
                        self.refresh(forceRescan: true)
                    } else {
                        self.onChange?()
                    }
                }
                self.dispatchScan()
            }
        }
    }

    private struct DirectoryRead {
        let listing: Listing
        let visible: [MediaItem]
        let order: ListingOrder
        let volume: VolumeKind
        let cacheEntry: DirectoryIndexCache.Entry?
    }

    private static func readDirectory(_ url: URL, order: ListingOrder, trustingCache: Bool,
                                      forceRescan: Bool = false,
                                      verifyCachedAccess: Bool = false,
                                      shouldContinue: () -> Bool = { true },
                                      onPartial: (([MediaItem], VolumeKind) -> Void)? = nil) throws -> DirectoryRead {
        guard shouldContinue() else { throw CancellationError() }
        let cached = forceRescan ? nil : DirectoryIndexCache.shared.listing(for: url, validate: trustingCache)
        if cached != nil, verifyCachedAccess { try MediaEnumerator.verifyReadableDirectory(url) }
        let volume = (cached != nil ? DirectoryIndexCache.shared.memorySnapshot(for: url)?.volume : nil)
            ?? VolumeKind.of(url)
        let items: [MediaItem]
        if let cached {
            items = cached
        } else {
            items = try MediaEnumerator.scanStreaming(url, volume: volume,
                                                      shouldContinue: shouldContinue,
                                                      onPartial: onPartial.map { partial in { partial($0, volume) } })
        }
        guard shouldContinue() else { throw CancellationError() }
        let entry = cached == nil ? DirectoryIndexCache.prepareEntry(items, for: url, volume: volume) : nil
        let listing = Listing(items, order: order)
        return DirectoryRead(listing: listing, visible: order.visibleItems(from: listing), order: order,
                             volume: volume, cacheEntry: entry)
    }

    private func accept(_ contents: DirectoryRead, store: Bool = true) {
        if store, let entry = contents.cacheEntry { DirectoryIndexCache.shared.store(entry) }
        loadError = nil
        volume = contents.volume
        let renamed = pendingRename
        pendingRename = nil
        install(contents.listing, orderedBy: contents.order, visible: contents.visible, renamed: renamed)
        onStatus?("", .directoryDone)
    }

    private func apply(_ items: [MediaItem]) {
        let order = listingOrder()
        setListing(Listing(items, order: order))
        publish(order.visibleItems(from: listing))
    }

    /// A scan can outlive a toolbar change. Reuse its sorted result when only
    /// the filter changed, and always publish the user's latest order.
    private func install(_ prepared: Listing, orderedBy previous: ListingOrder, visible: [MediaItem],
                         renamed: (source: MediaItem, destination: URL)? = nil) {
        let current = listingOrder()
        var prepared = prepared
        if previous.key != current.key || previous.ascending != current.ascending {
            prepared.sort(using: current)
        }
        setListing(prepared)
        publish(current == previous ? visible : current.visibleItems(from: listing), renamed: renamed)
    }

    // MARK: - Sorting and filtering

    private struct Listing {
        private(set) var items: [MediaItem]
        let files: PhotoCatalog.Files
        private(set) var suffixes: [String]
        let availableExtensions: [(suffix: String, count: Int)]

        /// Empty and removal-only lists are already ordered. New scans sort
        /// on the worker before any search or extension filter is applied.
        init(_ items: [MediaItem], order: ListingOrder? = nil) {
            self.items = order.map { items.sorted(by: $0.precedes) } ?? items
            files = PhotoCatalog.Files(self.items)
            var counts = [String: Int]()
            // 和 items 保持同一索引。目录名即使带点也不参与后缀统计。
            suffixes = self.items.map { item in
                guard !item.isDirectory else { return "" }
                let suffix = Self.suffix(item)
                counts[suffix, default: 0] += 1
                return suffix
            }
            availableExtensions = Self.ranked(counts)
        }

        /// 沿用未删除项目的排列和后缀，按连续区间拷贝，避免批量删除反复移动数组。
        init(_ previous: Listing, removing rows: IndexSet, dropped: [MediaItem]) {
            let kept = IndexSet(previous.items.indices).subtracting(rows)
            var items = [MediaItem](), suffixes = [String]()
            items.reserveCapacity(kept.count)
            suffixes.reserveCapacity(kept.count)
            for range in kept.rangeView {
                items.append(contentsOf: previous.items[range])
                suffixes.append(contentsOf: previous.suffixes[range])
            }
            var counts = Dictionary(uniqueKeysWithValues: previous.availableExtensions.map { ($0.suffix, $0.count) })
            for row in rows where !previous.items[row].isDirectory {
                let ext = previous.suffixes[row]
                counts[ext, default: 0] -= 1
                if counts[ext] == 0 { counts[ext] = nil }
            }
            self.items = items
            self.suffixes = suffixes
            files = previous.files.removing(dropped, remaining: items)
            availableExtensions = Self.ranked(counts)
        }

        private static func ranked(_ counts: [String: Int]) -> [(suffix: String, count: Int)] {
            counts.map { (suffix: $0.key, count: $0.value) }.sorted {
                if $0.count != $1.count { return $0.count > $1.count }
                return $0.suffix.localizedStandardCompare($1.suffix) == .orderedAscending
            }
        }

        private static func suffix(_ item: MediaItem) -> String {
            item.isDirectory ? "" : (item.name as NSString).pathExtension.lowercased()
        }

        mutating func sort(using order: ListingOrder) {
            items.sort(by: order.precedes)
            suffixes = items.map(Self.suffix)
        }
    }

    private struct ListingOrder: Equatable {
        let key: SortKey
        let ascending: Bool
        let extensions: Set<String>
        let needle: String

        var precedes: (MediaItem, MediaItem) -> Bool {
            BrowserSession.comparator(key: key, ascending: ascending)
        }

        func visibleItems(from listing: Listing) -> [MediaItem] {
            if extensions.isEmpty && needle.isEmpty { return listing.items }
            return listing.items.indices.compactMap { index in
                let item = listing.items[index]
                guard item.isDirectory || extensions.isEmpty || extensions.contains(listing.suffixes[index])
                    else { return nil }
                guard needle.isEmpty ||
                    item.name.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                    else { return nil }
                return item
            }
        }
    }

    private func listingOrder(searchText: String? = nil) -> ListingOrder {
        ListingOrder(key: sortKey, ascending: ascending, extensions: selectedExtensions,
                     needle: (searchText ?? searchQuery).trimmingCharacters(in: .whitespaces))
    }

    private func resort() {
        let order = listingOrder()
        listing.sort(using: order)
        publish(order.visibleItems(from: listing))
        onChange?()
    }

    /// 在替换旧清单和选区之前读取可见位置。排序、目录导航和删除仍走各自的逻辑。
    private func refilter(reorder: Bool = false, metadataUpdate: Bool = false) {
        if reorder { sortedCandidates = listingOrder().visibleItems(from: listing) }
        let visible = filtered(sortedCandidates)
        if visible != items {
            onWillFilter?()
            publishSelection(visible)
        } else if metadataUpdate {
            return
        }
        onChange?()
    }

    /// 旧顺序只在重排时借用。结果为空时保留它，直至同目录再次出现结果。
    struct FilterAnchor {
        let items: [MediaItem]
        let index: Int
        let top: CGFloat
        var item: MediaItem { items[index] }
    }

    /// 只决定滚动目标，绝不把替代文件加入选区。
    func filterTarget(for anchor: FilterAnchor) -> Int? {
        guard !items.isEmpty else { return nil }
        let item = anchor.item
        if let exact = index(of: item.url) { return exact }
        if item.isPhoto {
            let stem = (item.name as NSString).deletingPathExtension
            if let sibling = items.firstIndex(where: {
                $0.isPhoto && ($0.name as NSString).deletingPathExtension == stem
            }) { return sibling }
        }
        // 按筛选前的顺序向两侧查找，距离相同时优先下一项。
        let positions = Dictionary(items.indices.map { (items[$0].url, $0) }, uniquingKeysWith: { first, _ in first })
        for distance in 1..<anchor.items.count {
            let next = anchor.index + distance
            if next < anchor.items.count, let index = positions[anchor.items[next].url] { return index }
            let previous = anchor.index - distance
            if previous >= 0, let index = positions[anchor.items[previous].url] { return index }
        }
        // 两批结果完全不重叠时，取原文件在当前排序中的插入点。
        let before = Self.comparator(key: sortKey, ascending: ascending)
        return items.firstIndex { !before($0, item) } ?? (items.count - 1)
    }

    private func publish(_ candidates: [MediaItem], renamed: (source: MediaItem, destination: URL)? = nil) {
        sortedCandidates = candidates
        publishSelection(filtered(candidates), renamed: renamed)
    }

    private func filtered(_ candidates: [MediaItem]) -> [MediaItem] {
        guard filters.hasMetadata else { return candidates }
        return candidates.filter { photoCatalog.matches($0, filters: filters) }
    }

    /// A name can be reused while a folder is being refreshed or a multi-selection
    /// is parked behind detail. Never give a replacement the old file's selection.
    struct SelectionSnapshot {
        private var originals: [URL: MediaItem] = [:]

        init(_ selected: [MediaItem], renamed: (source: MediaItem, destination: URL)? = nil) {
            originals.reserveCapacity(selected.count)
            for item in selected {
                let url = renamed.flatMap { $0.source == item ? $0.destination : nil } ?? item.url
                originals[url] = item
            }
        }

        mutating func followRename(_ change: FileOperations.Reversal) {
            guard let old = change.destination, let original = originals.removeValue(forKey: old) else { return }
            originals[change.source] = original
        }

        func matches(in items: [MediaItem]) -> IndexSet {
            guard !originals.isEmpty else { return [] }
            return IndexSet(items.indices.filter { index in
                let item = items[index]
                guard let original = originals[item.url], original.isDirectory == item.isDirectory else { return false }
                if original.fileID != 0 && item.fileID != 0 {
                    // An in-place edit can change size and mtime without changing the file.
                    return original.fileID == item.fileID && original.created == item.created
                }
                // SMB may not supply file IDs. Use the version already returned by
                // enumeration instead of issuing a stat per selected photograph.
                return original.created == item.created && original.modified == item.modified && original.size == item.size
            })
        }
    }

    /// Publishing a directory, filter or refresh must never give an unselected
    /// item an implicit target for copy, move or delete.
    private func publishSelection(_ visible: [MediaItem], renamed: (source: MediaItem, destination: URL)? = nil,
                                  afterRemoval next: URL? = nil) {
        guard items != visible else { return }
        let previous = SelectionSnapshot(selectedItems, renamed: renamed)
        replacementRows = changedVersions(in: visible)
        listingRevision += 1
        items = visible
        selection = previous.matches(in: visible)
        if selection.isEmpty, let next, let index = visible.firstIndex(where: { $0.url == next }) {
            // Only a deliberate removal may advance to the adjacent item.
            selection = IndexSet(integer: index)
        }
    }

    private static func comparator(key: SortKey, ascending: Bool) -> (MediaItem, MediaItem) -> Bool {
        { left, right in
            // Directories always lead, matching Finder.
            if left.isDirectory != right.isDirectory { return left.isDirectory }
            let result: ComparisonResult
            switch key {
            case .name:
                result = left.name.localizedStandardCompare(right.name)
            case .dateModified:
                result = compare(left.modified, right.modified)
            case .dateCreated:
                result = compare(left.created, right.created)
            case .size:
                result = compare(left.size, right.size)
            case .kind:
                result = left.kind.rawValue == right.kind.rawValue
                    ? left.name.localizedStandardCompare(right.name)
                    : (left.kind.rawValue < right.kind.rawValue ? .orderedAscending : .orderedDescending)
            }
            if result == .orderedSame { return left.name.localizedStandardCompare(right.name) == .orderedAscending }
            return ascending ? result == .orderedAscending : result == .orderedDescending
        }
    }

    private static func compare<T: Comparable>(_ left: T, _ right: T) -> ComparisonResult {
        left == right ? .orderedSame : (left < right ? .orderedAscending : .orderedDescending)
    }

    func setSort(key: SortKey, ascending: Bool) {
        guard sortKey != key || self.ascending != ascending else { return }
        suppressSortObserver = true
        sortKey = key
        self.ascending = ascending
        suppressSortObserver = false
        resort()
    }

    func toggleSort(_ key: SortKey) {
        if sortKey == key {
            setSort(key: key, ascending: !ascending)
        } else {
            setSort(key: key, ascending: key.ascendingByDefault)
        }
    }

    // MARK: - Selection and navigation

    func select(index: Int, extending: Bool = false, toggling: Bool = false) {
        guard items.indices.contains(index) else { return }
        if toggling {
            if selection.contains(index) { selection.remove(index) } else { selection.insert(index) }
        } else if extending, let anchor = selection.first {
            selection = IndexSet(integersIn: min(anchor, index)...max(anchor, index))
        } else {
            selection = IndexSet(integer: index)
        }
        onChange?()
    }

    func setSelection(_ indexes: IndexSet) {
        let valid = indexes.intersection(IndexSet(items.indices))
        guard valid != selection else { return }
        selection = valid
        onChange?()
    }

    func select(_ url: URL) {
        guard let index = index(of: url) else { return }
        select(index: index)
    }

    func selectAll() {
        if filters.isEmpty {
            selection = IndexSet(integersIn: 0..<items.count)
        } else {
            selection = IndexSet(items.indices.filter { !items[$0].isDirectory })
        }
        onChange?()
    }

    func clearSelection() {
        selection = IndexSet()
        onChange?()
    }

    func adjacentItem(_ delta: Int) -> Int? {
        guard delta != 0 else { return nil }
        let indexes = displayableIndices
        guard let start = selection.first else { return delta > 0 ? indexes.first : indexes.last }
        return delta > 0 ? indexes.integerGreaterThan(start) : indexes.integerLessThan(start)
    }

    func canStep(_ delta: Int) -> Bool { adjacentItem(delta) != nil }

    /// Steps to the next displayable entry, skipping folders and sidecars.
    func step(_ delta: Int) {
        guard let next = adjacentItem(delta) else { return }
        selection = IndexSet(integer: next)
        onChange?()
    }

    func selectFirst() {
        selection = displayableIndices.first.map { IndexSet(integer: $0) } ?? IndexSet()
        onChange?()
    }

    func selectLast() {
        selection = displayableIndices.last.map { IndexSet(integer: $0) } ?? IndexSet()
        onChange?()
    }

    // MARK: - File operations

    /// 文件操作完成之后移除已处理的项目。只有连续选片时才自动接续。
    func forget(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        removeFromListing(urls)
    }

    /// 移到废纸篓。回收站位置和搬法都是本应用自己的（见 `FileOperations`）。
    func moveSelectionToTrash(completion: (() -> Void)? = nil) {
        let urls = selectedItems.map(\.url)
        guard !urls.isEmpty else { completion?(); return }
        fileOperations.run(.trash, urls: urls, expectedItems: selectedItems, progress: { [weak self] text in
            self?.onStatus?(text, .busy)
        }, completion: { [weak self] outcome in
            guard let self else { completion?(); return }
            self.finish(outcome, verb: L("移到废纸篓"))
            completion?()
        })
    }

    private func finish(_ outcome: FileOperations.Outcome, verb: String) {
        if !outcome.done.isEmpty { removeFromListing(outcome.done) }
        onStatus?(outcome.summary(verb: verb), outcome.failed.isEmpty ? .notice : .error)
    }

    /// 独立检查脚本使用的同步路径。只移除确实移动成功的项目。
    @discardableResult
    func transfer(_ urls: [URL], to destination: URL, move: Bool) -> Int {
        var done: [URL] = []
        var lastError: String?
        let target = FileOperations.TransferTarget()
        for url in urls where url.deletingLastPathComponent() != destination {
            do {
                _ = try FileOperations.transfer(url, to: destination, move: move, targetFolder: target,
                                                progress: { _, _, _ in })
                done.append(url)
            } catch {
                lastError = "\(url.lastPathComponent)：\(error.localizedDescription)"
            }
        }
        if let lastError { onStatus?(L("操作失败：%@", lastError), .error) }
        else if !done.isEmpty { onStatus?(move ? L("已移动 %@ 项", String(done.count)) : L("已拷贝 %@ 项", String(done.count)), .notice) }
        if !done.isEmpty { DirectoryIndexCache.shared.invalidateDirectory(destination) }
        if move, !done.isEmpty {
            for folder in Set(done.map({ $0.deletingLastPathComponent() })) {
                DirectoryIndexCache.shared.invalidateDirectory(folder)
            }
            removeFromListing(done)
        }
        return done.count
    }

    private enum Edit {
        case rename(MediaItem, String)
        case createFolder(URL, String)

        var verb: String {
            switch self {
            case .rename: return L("重命名")
            case .createFolder: return L("创建文件夹")
            }
        }

        func apply() throws -> FileOperations.Reversal {
            let rawName: String
            switch self {
            case .rename(_, let name), .createFolder(_, let name): rawName = name
            }
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else {
                throw NSError(domain: "PhotoBrowser.FileOperations", code: 5, userInfo: [
                    NSLocalizedDescriptionKey: L("请输入有效名称，不能留空、使用路径或仅输入「.」「..」。")
                ])
            }
            let change: FileOperations.Reversal
            switch self {
            case .rename(let item, _):
                let target = item.url.deletingLastPathComponent().appendingPathComponent(name, isDirectory: item.isDirectory)
                change = try FileOperations.rename(item, to: target)
            case .createFolder(let parent, _):
                change = try FileOperations.createFolder(named: name, in: parent)
            }
            DirectoryIndexCache.shared.invalidateDirectory(change.source.deletingLastPathComponent())
            return change
        }
    }

    @discardableResult
    private func finishEdit(_ edit: Edit, result: Result<FileOperations.Reversal, Error>) -> Bool {
        switch result {
        case .failure(let error):
            onStatus?(L("%@失败：%@", edit.verb, error.localizedDescription), .error)
            return false
        case .success(let change):
            let target = change.source
            onEditCommitted?(edit.verb, change)
            if directory?.standardizedFileURL.path == target.deletingLastPathComponent().standardizedFileURL.path {
                followRename(change)
                refresh(trustingCache: false, forceRescan: true)
            }
            onStatus?(L("已%@「%@」", edit.verb, target.lastPathComponent), .notice)
            return true
        }
    }

    func followRename(_ inverse: FileOperations.Reversal) {
        guard let old = inverse.destination else { return }
        if let previous = pendingRename, previous.destination == old {
            pendingRename = (previous.source, inverse.source)
            return
        }
        guard let index = index(of: old),
              selection.contains(index), let item = item(at: index) else { return }
        pendingRename = (item, inverse.source)
    }

    private func submitEdit(_ edit: Edit) {
        onStatus?(L("正在%@…", edit.verb), .busy)
        fileOperations.performEdit(edit.apply) { [weak self] result in
            self?.finishEdit(edit, result: result)
        }
    }

    func renameInBackground(_ item: MediaItem, to name: String) {
        guard name.trimmingCharacters(in: .whitespacesAndNewlines) != item.name else { return }
        submitEdit(.rename(item, name))
    }

    func createFolderInBackground(named name: String, in directory: URL) {
        submitEdit(.createFolder(directory, name))
    }

    @discardableResult
    func rename(_ item: MediaItem, to newName: String) -> Bool {
        guard newName.trimmingCharacters(in: .whitespacesAndNewlines) != item.name else { return false }
        let edit = Edit.rename(item, newName)
        return finishEdit(edit, result: Result { try edit.apply() })
    }

    func createFolder(named name: String = L("新建文件夹")) {
        guard let directory else { return }
        let edit = Edit.createFolder(directory, name)
        finishEdit(edit, result: Result { try edit.apply() })
    }

    private func removeFromListing(_ urls: [URL]) {
        // 只为可能命中的文件解析完整路径。后台任务完成时用户可能已换目录。
        let names = Set(urls.map(\.lastPathComponent))
        let paths = Set(urls.map(\.path))
        func removed(_ item: MediaItem) -> Bool { names.contains(item.name) && paths.contains(item.url.path) }
        var rows = IndexSet()
        for (index, item) in listing.items.enumerated() where removed(item) {
            rows.insert(index)
            if rows.count == paths.count { break }
        }
        guard !rows.isEmpty else { return }
        // 删除最后一张照片后，下一次 ⌘退格不能指向整个目录或伴随的 XMP。
        // 操作完成前用户可能已改选，也可能只成功处理了部分选区。
        func canContinue(_ item: MediaItem) -> Bool { item.isPhoto || item.isNativelyPlayableVideo }
        var next: URL?
        if let first = selection.first,
           selection.allSatisfy({ canContinue(items[$0]) && removed(items[$0]) }) {
            func survives(_ item: MediaItem) -> Bool { canContinue(item) && !removed(item) }
            next = items.dropFirst(first + 1).first(where: survives)?.url
                ?? items.prefix(first).last(where: survives)?.url
            selection.removeAll()
        }
        // 删除不改变余下条目的顺序，同时移除筛选隐藏的文件，避免清除条件时重新出现。
        let complete = sortedCandidates.count == listing.items.count
        let dropped = rows.map { listing.items[$0] }
        setListing(Listing(listing, removing: rows, dropped: dropped), removing: dropped)
        if complete { sortedCandidates = listing.items }
        else { sortedCandidates.removeAll(where: removed) }
        publishSelection(filtered(sortedCandidates), afterRemoval: next)
        onChange?()
    }

}
