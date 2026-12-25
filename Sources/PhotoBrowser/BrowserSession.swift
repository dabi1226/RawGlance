import AppKit
import PhotoBrowserCore

/// The three ways the shell can show a folder, in the order they appear in the toolbar and the
/// 显示 menu: a table, a wall of tiles, and one photo at a time. The waterfall was folded into
/// the wall: one thumbnail surface, with the tile size chosen from fixed steps.
enum ViewMode: Int, CaseIterable {
    case list, grid, single
    var title: String {
        switch self {
        case .list: return "列表"
        case .grid: return "缩略图"
        case .single: return "大图"
        }
    }
    var symbol: String {
        switch self {
        case .list: return "list.bullet"
        case .grid: return "square.grid.2x2"
        case .single: return "photo"
        }
    }
    /// Whether this mode draws many photos at once. It decides whether the shell keeps a
    /// thumbnail wall loading, and whether ⌘+ / ⌘- resize the tiles or scale the current photo.
    var isWall: Bool { self == .grid }
}

enum SortKey: Int, CaseIterable {
    case name, dateModified, dateCreated, size, kind
    var title: String {
        switch self {
        case .name: return "名称"
        case .dateModified: return "修改日期"
        case .dateCreated: return "创建日期"
        case .size: return "大小"
        case .kind: return "种类"
        }
    }
    var shortTitle: String {
        switch self {
        case .name: return "名称"
        case .dateModified: return "修改"
        case .dateCreated: return "创建"
        case .size: return "大小"
        case .kind: return "种类"
        }
    }
    var ascendingByDefault: Bool {
        switch self {
        case .name, .kind: return true
        case .dateModified, .dateCreated, .size: return false
        }
    }
}

enum ContentFilter: Int, CaseIterable {
    case all, images, videos, raw
    var title: String {
        switch self {
        case .all: return "全部"
        case .images: return "图片"
        case .videos: return "视频"
        case .raw: return "RAW"
        }
    }
    func accepts(_ kind: MediaKind) -> Bool {
        switch self {
        case .all: return true
        case .images: return kind == .image
        case .videos: return kind == .video || kind == .audio
        case .raw: return kind == .raw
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
    private(set) var items: [MediaItem] = []
    private(set) var selection = IndexSet()
    private(set) var volume: VolumeKind = .unknown
    private(set) var isLoading = false
    private(set) var loadError: String?

    /// Ordering and filtering. Assigning any of these re-sorts and keeps the selected photo.
    private var suppressSortObserver = false
    var sortKey: SortKey = .name { didSet { if !suppressSortObserver { resort() } } }
    var ascending = true { didSet { if !suppressSortObserver { resort() } } }
    var filter: ContentFilter = .all { didSet { resort() } }
    private var searchQuery = ""
    var searchText: String {
        get { searchQuery }
        set {
            guard searchQuery != newValue else { return }
            searchQuery = newValue
            resort()
        }
    }

    var onChange: (() -> Void)?
    var onStatus: ((String) -> Void)?

    private let scanQueue = DispatchQueue(label: "PhotoBrowser.enumerate", qos: .userInitiated, attributes: .concurrent)
    private let tokenLock = NSLock()
    private var scanToken = 0
    private var activeScans = 0
    private var pendingScan: (url: URL, token: Int, trustingCache: Bool)?
    private let addressQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "PhotoBrowser.address"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 2
        return queue
    }()
    private var addressToken = 0
    private var checkingAddress = false
    /// Everything the directory contained, before filtering and sorting.
    private var listing: [MediaItem] = []
    /// 删掉／移走之后想接着选中的那一项（原位置的下一个），只在重排时用一次。
    private var selectionHint: URL?

    // MARK: - The current photo

    /// File actions always refer to the actual selection, including folders.
    var current: MediaItem? { selection.first.flatMap { item(at: $0) } }
    private(set) var listingRevision = 0
    /// 目录未筛选前的总条目数，用于在开启类型筛选或搜索时显示「当前 / 总计」。
    var totalUnfilteredCount: Int { listing.count }

    var currentURL: URL? { current?.url }
    func item(at index: Int) -> MediaItem? { items.indices.contains(index) ? items[index] : nil }
    func index(of url: URL) -> Int? { items.firstIndex { $0.url == url } }
    var selectedItems: [MediaItem] { selection.compactMap { items.indices.contains($0) ? items[$0] : nil } }

    // MARK: - Loading

    private func nextScanToken() -> Int {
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
        selection = IndexSet()
        // 网络目录缓存先行（SWR）：本机内存已有清单时直接毫秒级铺上屏并开始取本机缩略图，
        // 超过保鲜期的部分交给后台静默核实 mtime，不再先清空成白墙干等 SMB 往返。
        if let snapshot = DirectoryIndexCache.shared.memorySnapshot(for: url) {
            if snapshot.isFresh {
                pendingScan = nil
                isLoading = false
                loadError = nil
                volume = snapshot.volume
                apply(snapshot.items)
                onStatus?("已读取 · \(snapshot.items.count) 个项目（用缓存清单）")
                onChange?()
                return
            } else if snapshot.volume == .network {
                volume = snapshot.volume
                apply(snapshot.items)
                beginScan(url, token: token, trustingCache: true)
                return
            }
        }
        listing = []; apply([])
        beginScan(url, token: token, trustingCache: true)
    }

    /// A typed destination replaces the current directory only after it can be read.
    func loadAddress(_ url: URL, completion: @escaping (Result<Void, Error>) -> Void) {
        cancelAddressCheck()
        checkingAddress = true
        let token = addressToken
        let changingDirectory = directory?.path != url.path
        let order = listingOrder(searchText: changingDirectory ? "" : searchText)
        addressQueue.addOperation { [weak self] in
            let result = Result {
                try Self.readDirectory(url, order: order, trustingCache: false, verifyCachedAccess: true)
            }
            DispatchQueue.main.async {
                guard let self, self.checkingAddress, self.addressToken == token else { return }
                self.checkingAddress = false
                switch result {
                case .success(let contents):
                    _ = self.nextScanToken()
                    self.pendingScan = nil
                    self.isLoading = false
                    self.directory = url
                    if changingDirectory {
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
    }

    @discardableResult
    func cancelAddressCheck() -> Bool {
        guard checkingAddress else { return false }
        checkingAddress = false
        addressToken += 1
        addressQueue.cancelAllOperations()
        return true
    }

    /// 重读当前目录。
    ///
    /// `trustingCache: false` 用于**已经知道目录变了**的场合（FSEvents 报过变化）：那时不能被
    /// 保鲜期挡住，否则刚拷进来的照片要等窗口过期才出现。它不比平时贵：只是跳过“零 I/O 直接给缓存”
    /// 那条捷径，改成先 stat 一次目录 mtime——mtime 没动（变化在子目录深处）就直接用缓存清单。
    func refresh(trustingCache: Bool = true) {
        guard let directory, !isLoading else { return }
        let token = nextScanToken()
        beginScan(directory, token: token, trustingCache: trustingCache)
    }

    private func beginScan(_ url: URL, token: Int, trustingCache: Bool) {
        isLoading = true; loadError = nil
        pendingScan = (url, token, trustingCache)
        onStatus?(items.isEmpty ? "正在读取目录…" : "正在后台核实目录…")
        onChange?()
        dispatchScan()
    }

    private func dispatchScan() {
        // A stuck old source cannot consume the current source's only worker. Repeated
        // navigation replaces the pending URL, instead of queuing one scan per click.
        guard activeScans < 2, let request = pendingScan else { return }
        pendingScan = nil; activeScans += 1
        let order = listingOrder()
        scanQueue.async { [weak self] in
            // 冷启动首次进曾访问过的网络目录（内存还没装入，但本机 SSD 有 plist）：
            // 先在 <1ms 内从本机 SSD 读出快照送上屏，再去跑 SMB 目录 mtime 校验。
            if request.trustingCache,
               let self, self.isScanCurrent(request.token),
               let snapshot = DirectoryIndexCache.shared.localSnapshot(for: request.url),
               !snapshot.isFresh, snapshot.volume == .network {
                let previewVisible = order.visibleItems(from: snapshot.items)
                DispatchQueue.main.async {
                    guard self.isScanCurrent(request.token), self.isLoading, self.items.isEmpty else { return }
                    self.volume = snapshot.volume
                    self.listing = snapshot.items
                    let currentOrder = self.listingOrder()
                    self.publish(currentOrder == order ? previewVisible : currentOrder.visibleItems(from: snapshot.items))
                    self.onStatus?("已显示缓存清单 · 正在后台核实…")
                    self.onChange?()
                }
            }

            let result = Result {
                try Self.readDirectory(
                    request.url,
                    order: order,
                    trustingCache: request.trustingCache,
                    shouldContinue: { [weak self] in self?.isScanCurrent(request.token) == true },
                    onPartial: { [weak self] partialItems in
                        guard let self, self.isScanCurrent(request.token) else { return }
                        let partialVisible = order.visibleItems(from: partialItems)
                        DispatchQueue.main.async {
                            guard self.isScanCurrent(request.token), self.isLoading else { return }
                            self.listing = partialItems
                            let currentOrder = self.listingOrder()
                            self.publish(currentOrder == order ? partialVisible : currentOrder.visibleItems(from: partialItems))
                            self.onStatus?("正在读取目录（已发现 \(partialItems.count) 个项目）…")
                            self.onChange?()
                        }
                    }
                )
            }
            let failedVolume: VolumeKind
            if case .failure = result { failedVolume = VolumeKind.of(request.url) }
            else { failedVolume = .unknown }
            DispatchQueue.main.async {
                guard let self else { return }
                self.activeScans -= 1
                if self.isScanCurrent(request.token) {
                    self.isLoading = false
                    switch result {
                    case .success(let contents):
                        self.accept(contents)
                    case .failure(let error):
                        if !(error is CancellationError) {
                            self.volume = failedVolume
                            self.apply([])
                            self.loadError = error.localizedDescription
                            self.onStatus?("目录不可用：" + error.localizedDescription)
                        }
                    }
                    self.onChange?()
                }
                self.dispatchScan()
            }
        }
    }

    private struct DirectoryRead {
        let items: [MediaItem]
        let visible: [MediaItem]
        let order: ListingOrder
        let volume: VolumeKind
        let cacheEntry: DirectoryIndexCache.Entry?
    }

    private static func readDirectory(_ url: URL, order: ListingOrder, trustingCache: Bool,
                                      verifyCachedAccess: Bool = false,
                                      shouldContinue: () -> Bool = { true },
                                      onPartial: (([MediaItem]) -> Void)? = nil) throws -> DirectoryRead {
        let cached = DirectoryIndexCache.shared.listing(for: url, validate: trustingCache)
        if cached != nil, verifyCachedAccess { try MediaEnumerator.verifyReadableDirectory(url) }
        let volume = VolumeKind.of(url)
        let items: [MediaItem]
        if let cached {
            items = cached
        } else {
            items = try MediaEnumerator.scanStreaming(url, volume: volume,
                                                      shouldContinue: shouldContinue,
                                                      onPartial: onPartial)
        }
        guard shouldContinue() else { throw CancellationError() }
        let entry = cached == nil ? DirectoryIndexCache.prepareEntry(items, for: url, volume: volume) : nil
        return DirectoryRead(items: items, visible: order.visibleItems(from: items), order: order,
                             volume: volume, cacheEntry: entry)
    }

    private func accept(_ contents: DirectoryRead) {
        if let entry = contents.cacheEntry { DirectoryIndexCache.shared.store(entry) }
        loadError = nil
        volume = contents.volume
        listing = contents.items
        let order = listingOrder()
        publish(order == contents.order ? contents.visible : order.visibleItems(from: listing))
        let suffix = contents.cacheEntry == nil ? "（用缓存清单）" : ""
        onStatus?("已读取 · \(listing.count) 个项目" + suffix)
    }

    private func apply(_ items: [MediaItem]) {
        listing = items
        resort(notify: false)
    }

    // MARK: - Sorting and filtering

    private struct ListingOrder: Equatable {
        let key: SortKey
        let ascending: Bool
        let filter: ContentFilter
        let needle: String

        func visibleItems(from listing: [MediaItem]) -> [MediaItem] {
            var visible = listing.filter { item in
                // Keep folders reachable while filtering media types.
                guard item.isDirectory || filter.accepts(item.kind) else { return false }
                guard !needle.isEmpty else { return true }
                return item.name.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
            visible.sort(by: BrowserSession.comparator(key: key, ascending: ascending))
            return visible
        }
    }

    private func listingOrder(searchText: String? = nil) -> ListingOrder {
        ListingOrder(key: sortKey, ascending: ascending, filter: filter,
                     needle: (searchText ?? searchQuery).trimmingCharacters(in: .whitespaces))
    }

    private func resort(notify: Bool = true) {
        publish(listingOrder().visibleItems(from: listing))
        if notify { onChange?() }
    }

    private func publish(_ visible: [MediaItem]) {
        let previousURLs = Set(selectedItems.map(\.url))
        if items != visible { listingRevision += 1 }
        items = visible
        let retained = IndexSet(visible.indices.filter { previousURLs.contains(visible[$0].url) })
        if !retained.isEmpty {
            selection = retained
        } else if let hint = selectionHint, let index = visible.firstIndex(where: { $0.url == hint }) {
            // 刚删掉／移走的那一批：访达会选中原位置的下一个，这里照做。
            selection = IndexSet(integer: index)
        } else {
            let first = visible.firstIndex { $0.isDisplayable }
                ?? visible.firstIndex { $0.kind.isMedia }
                ?? visible.indices.first
            selection = first.map { IndexSet(integer: $0) } ?? IndexSet()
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
        selection = IndexSet(integersIn: 0..<items.count)
        onChange?()
    }

    func clearSelection() {
        selection = IndexSet()
        onChange?()
    }

    /// True when stepping in `delta` (-1 or +1) can reach another displayable entry.
    func canStep(_ delta: Int) -> Bool {
        guard !items.isEmpty, delta != 0 else { return false }
        let start = selection.first ?? (delta > 0 ? -1 : items.count)
        var next = start + delta
        while items.indices.contains(next), !items[next].isDisplayable { next += delta }
        return items.indices.contains(next)
    }

    /// Steps to the next displayable entry, skipping folders and undecodable files.
    func step(_ delta: Int) {
        guard !items.isEmpty else { return }
        let start = selection.first ?? (delta > 0 ? -1 : items.count)
        var next = start + delta
        while items.indices.contains(next), !items[next].isDisplayable { next += delta }
        guard items.indices.contains(next) else { return }
        selection = IndexSet(integer: next)
        onChange?()
    }

    func selectFirst() {
        selection = items.firstIndex { $0.isDisplayable }.map { IndexSet(integer: $0) } ?? IndexSet()
        onChange?()
    }

    func selectLast() {
        selection = items.lastIndex { $0.isDisplayable }.map { IndexSet(integer: $0) } ?? IndexSet()
        onChange?()
    }

    // MARK: - File operations

    /// 文件操作完成之后，把这些项从清单里去掉（并接着选中原位置的下一个）。
    func forget(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        removeFromListing(urls)
    }

    /// 移到废纸篓。回收站位置和搬法都是本应用自己的（见 `FileOperations`）。
    func moveSelectionToTrash(completion: (() -> Void)? = nil) {
        let urls = selectedItems.map(\.url)
        guard !urls.isEmpty else { completion?(); return }
        FileOperations.shared.run(.trash, urls: urls, progress: { [weak self] text in
            self?.onStatus?(text)
        }, completion: { [weak self] outcome in
            guard let self else { completion?(); return }
            self.finish(outcome, verb: "移到废纸篓")
            completion?()
        })
    }

    private func finish(_ outcome: FileOperations.Outcome, verb: String) {
        if !outcome.done.isEmpty { removeFromListing(outcome.done) }
        onStatus?(outcome.summary(verb: verb))
    }

    /// 同步的拷贝／移动：拖放收尾和测试用的简单路径；界面上的批量操作走 `FileOperations.run`。
    @discardableResult
    func transfer(_ urls: [URL], to destination: URL, move: Bool) -> Int {
        var done = 0
        var lastError: String?
        for url in urls where url.deletingLastPathComponent() != destination {
            do {
                _ = try FileOperations.transfer(url, to: destination, move: move, progress: { _, _, _ in })
                done += 1
            } catch {
                lastError = "\(url.lastPathComponent)：\(error.localizedDescription)"
            }
        }
        if let lastError { onStatus?("操作失败：\(lastError)") }
        else if done > 0 { onStatus?(move ? "已移动 \(done) 项" : "已拷贝 \(done) 项") }
        if move { removeFromListing(urls) }
        return done
    }

    @discardableResult
    func rename(_ item: MediaItem, to newName: String) -> Bool {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != item.name else { return false }
        let target = item.url.deletingLastPathComponent().appendingPathComponent(trimmed)
        do {
            try FileManager.default.moveItem(at: item.url, to: target)
            onStatus?("已重命名为 \(trimmed)")
            refresh()
            return true
        } catch {
            onStatus?("重命名失败：\(error.localizedDescription)")
            return false
        }
    }

    func createFolder(named name: String = "新建文件夹") {
        guard let directory else { return }
        let target = FileOperations.uniqueURL(for: name, in: directory)
        do {
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            onStatus?("已创建 \(target.lastPathComponent)")
            refresh()
        } catch {
            onStatus?("无法创建文件夹：\(error.localizedDescription)")
        }
    }

    private func removeFromListing(_ urls: [URL]) {
        let removed = Set(urls.map(\.path))
        // 被移走的第一项后面那一项：重排之后选它，和访达删完接着选下一个的行为一致。
        selectionHint = items.first { removed.contains($0.url.path) }
            .flatMap { victim in
                items.drop { $0.url != victim.url }.dropFirst().first?.url
            }
        listing.removeAll { removed.contains($0.url.path) }
        resort()
        selectionHint = nil
    }

}
