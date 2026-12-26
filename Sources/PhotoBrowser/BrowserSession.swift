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
    private(set) var items: [MediaItem] = []
    private(set) var selection = IndexSet()
    private(set) var volume: VolumeKind = .unknown
    private(set) var isLoading = false
    private(set) var loadError: String?

    /// Ordering and filtering. Assigning any of these re-sorts and keeps the selected photo.
    private var suppressSortObserver = false
    var sortKey: SortKey = .name { didSet { if !suppressSortObserver { resort() } } }
    var ascending = true { didSet { if !suppressSortObserver { resort() } } }
    let photoCatalog: PhotoCatalog
    private var sortedCandidates: [MediaItem] = []
    var onMetadataChange: (() -> Void)?
    var catalogRevision: Int { photoCatalog.revision }

    init(cache: ThumbnailCache = .shared,
         metadataReader: @escaping PhotoCatalog.Reader = PhotoMetadataInspector.read) {
        photoCatalog = PhotoCatalog(cache: cache, reader: metadataReader)
        photoCatalog.onChange = { [weak self] in
            guard let self else { return }
            // 补读分批更新进度和菜单，完成或取消后一次性刷新墙，不反复重排。
            if self.filters.hasMetadata && self.photoCatalog.progress == nil && self.photoCatalog.takeMembershipChange() {
                let updated = self.filtered(self.sortedCandidates)
                if updated != self.items {
                    self.publishSelection(updated)
                    self.onChange?()
                }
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
            if filters.extensions == oldValue.extensions {
                publishSelection(filtered(sortedCandidates))
                onChange?()
            } else {
                resort()
            }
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
            resort()
        }
    }

    var onChange: (() -> Void)?
    enum StatusKind { case opening, directory, directoryDone, busy, cancelling, metadata, notice, error }
    var onStatus: ((String, StatusKind) -> Void)?

    private let scanQueue = DispatchQueue(label: "PhotoBrowser.enumerate", qos: .userInitiated, attributes: .concurrent)
    private let tokenLock = NSLock()
    private var scanToken = 0
    private var activeScans = 0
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
    private var listing = Listing([]) {
        didSet { photoCatalog.replace(with: listing.files, directory: directory, provisional: isLoading) }
    }
    /// 删掉／移走之后想接着选中的那一项（原位置的下一个），只在重排时用一次。
    private var selectionHint: URL?
    private var pendingRename: (source: MediaItem, destination: URL)?

    // MARK: - The current photo

    /// File actions always refer to the actual selection, including folders.
    var current: MediaItem? { selection.first.flatMap { item(at: $0) } }
    private(set) var listingRevision = 0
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
        apply([])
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
    /// 用户点「重新读取」或应用刚改过文件时，即使目录时间戳未变也要完整枚举。
    func refresh(trustingCache: Bool = true, forceRescan: Bool = false) {
        guard let directory, forceRescan || !isLoading else { return }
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
        let publishPartial = listing.items.isEmpty
        scanQueue.async { [weak self] in
            // 冷启动首次进曾访问过的网络目录（内存还没装入，但本机 SSD 有 plist）：
            // 先在 <1ms 内从本机 SSD 读出快照送上屏，再去跑 SMB 目录 mtime 校验。
            if request.trustingCache,
               let self, self.isScanCurrent(request.token),
               let snapshot = DirectoryIndexCache.shared.localSnapshot(for: request.url),
               !snapshot.isFresh, snapshot.volume == .network {
                let preview = Listing(snapshot.items)
                let previewVisible = order.visibleItems(from: preview)
                DispatchQueue.main.async {
                    guard self.isScanCurrent(request.token), self.isLoading, self.items.isEmpty else { return }
                    self.volume = snapshot.volume
                    self.listing = preview
                    let currentOrder = self.listingOrder()
                    self.publish(currentOrder == order ? previewVisible : currentOrder.visibleItems(from: preview))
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
                    onPartial: { [weak self] partialItems in
                        guard publishPartial, let self, self.isScanCurrent(request.token) else { return }
                        let partial = Listing(partialItems)
                        let partialVisible = order.visibleItems(from: partial)
                        DispatchQueue.main.async {
                            guard self.isScanCurrent(request.token), self.isLoading else { return }
                            self.listing = partial
                            let currentOrder = self.listingOrder()
                            self.publish(currentOrder == order ? partialVisible : currentOrder.visibleItems(from: partial))
                            self.onStatus?(L("正在读取目录（已发现 %@ 个项目）…", String(partialItems.count)), .directory)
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
                            self.onStatus?(L("目录不可用：") + error.localizedDescription, .error)
                        }
                    }
                    self.onChange?()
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
                                      onPartial: (([MediaItem]) -> Void)? = nil) throws -> DirectoryRead {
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
                                                      onPartial: onPartial)
        }
        guard shouldContinue() else { throw CancellationError() }
        let entry = cached == nil ? DirectoryIndexCache.prepareEntry(items, for: url, volume: volume) : nil
        let listing = Listing(items)
        return DirectoryRead(listing: listing, visible: order.visibleItems(from: listing), order: order,
                             volume: volume, cacheEntry: entry)
    }

    private func accept(_ contents: DirectoryRead) {
        if let entry = contents.cacheEntry { DirectoryIndexCache.shared.store(entry) }
        loadError = nil
        volume = contents.volume
        listing = contents.listing
        let order = listingOrder()
        let renamed = pendingRename
        pendingRename = nil
        publish(order == contents.order ? contents.visible : order.visibleItems(from: listing),
                renamed: renamed)
        onStatus?("", .directoryDone)
    }

    private func apply(_ items: [MediaItem]) {
        listing = Listing(items)
        resort(notify: false)
    }

    // MARK: - Sorting and filtering

    private struct Listing {
        let items: [MediaItem]
        let files: PhotoCatalog.Files
        let suffixes: [String]
        let availableExtensions: [(suffix: String, count: Int)]

        init(_ items: [MediaItem]) {
            self.items = items
            files = PhotoCatalog.Files(items)
            var counts = [String: Int]()
            // 和 items 保持同一索引。目录名即使带点也不参与后缀统计。
            suffixes = items.map { item in
                guard !item.isDirectory else { return "" }
                let suffix = (item.name as NSString).pathExtension.lowercased()
                counts[suffix, default: 0] += 1
                return suffix
            }
            availableExtensions = counts.map { (suffix: $0.key, count: $0.value) }.sorted {
                if $0.count != $1.count { return $0.count > $1.count }
                return $0.suffix.localizedStandardCompare($1.suffix) == .orderedAscending
            }
        }
    }

    private struct ListingOrder: Equatable {
        let key: SortKey
        let ascending: Bool
        let extensions: Set<String>
        let needle: String

        func visibleItems(from listing: Listing) -> [MediaItem] {
            var visible: [MediaItem]
            if extensions.isEmpty && needle.isEmpty {
                visible = listing.items
            } else {
                visible = listing.items.indices.compactMap { index in
                    let item = listing.items[index]
                    guard item.isDirectory || extensions.isEmpty || extensions.contains(listing.suffixes[index])
                        else { return nil }
                    guard needle.isEmpty ||
                        item.name.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                        else { return nil }
                    return item
                }
            }
            visible.sort(by: BrowserSession.comparator(key: key, ascending: ascending))
            return visible
        }
    }

    private func listingOrder(searchText: String? = nil) -> ListingOrder {
        ListingOrder(key: sortKey, ascending: ascending, extensions: selectedExtensions,
                     needle: (searchText ?? searchQuery).trimmingCharacters(in: .whitespaces))
    }

    private func resort(notify: Bool = true) {
        publish(listingOrder().visibleItems(from: listing))
        if notify { onChange?() }
    }

    private func publish(_ candidates: [MediaItem], renamed: (source: MediaItem, destination: URL)? = nil) {
        sortedCandidates = candidates
        publishSelection(filtered(candidates), renamed: renamed)
    }

    private func filtered(_ candidates: [MediaItem]) -> [MediaItem] {
        guard filters.hasMetadata else { return candidates }
        return candidates.filter { photoCatalog.matches($0, filters: filters) }
    }

    /// Publishing a directory, filter or refresh must never give an unselected
    /// item an implicit target for copy, move or delete.
    private func publishSelection(_ visible: [MediaItem], renamed: (source: MediaItem, destination: URL)? = nil) {
        let previous = selectedItems
        let previousURLs = Set(previous.map { item in
            if let renamed, item == renamed.source { return renamed.destination }
            return item.url
        })
        if items != visible { listingRevision += 1 }
        items = visible
        guard !previousURLs.isEmpty else { selection = []; return }
        selection = IndexSet(visible.indices.filter { previousURLs.contains(visible[$0].url) })
        if selection.isEmpty, let hint = selectionHint, let index = visible.firstIndex(where: { $0.url == hint }) {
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
        FileOperations.shared.run(.trash, urls: urls, expectedItems: selectedItems, progress: { [weak self] text in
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
        for url in urls where url.deletingLastPathComponent() != destination {
            do {
                _ = try FileOperations.transfer(url, to: destination, move: move, progress: { _, _, _ in })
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

        func apply() throws -> URL {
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
            let target: URL
            switch self {
            case .rename(let item, _):
                target = item.url.deletingLastPathComponent().appendingPathComponent(name, isDirectory: item.isDirectory)
                try FileOperations.rename(item, to: target)
            case .createFolder(let parent, _):
                target = try FileOperations.createFolder(named: name, in: parent)
            }
            DirectoryIndexCache.shared.invalidateDirectory(target.deletingLastPathComponent())
            return target
        }
    }

    @discardableResult
    private func finishEdit(_ edit: Edit, result: Result<URL, Error>) -> Bool {
        switch result {
        case .failure(let error):
            onStatus?(L("%@失败：%@", edit.verb, error.localizedDescription), .error)
            return false
        case .success(let target):
            if directory?.standardizedFileURL.path == target.deletingLastPathComponent().standardizedFileURL.path {
                if case .rename(let source, _) = edit, selectedItems.contains(source) {
                    pendingRename = (source, target)
                }
                refresh(trustingCache: false, forceRescan: true)
            }
            onStatus?(L("已%@「%@」", edit.verb, target.lastPathComponent), .notice)
            return true
        }
    }

    private func submitEdit(_ edit: Edit) {
        onStatus?(L("正在%@…", edit.verb), .busy)
        FileOperations.shared.performEdit(edit.apply) { [weak self] result in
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
        let removed = Set(urls.map(\.path))
        let remaining = listing.items.filter { !removed.contains($0.url.path) }
        guard remaining.count != listing.items.count else { return }
        listing = Listing(remaining)
        guard let first = items.firstIndex(where: { removed.contains($0.url.path) }) else {
            // 可能是被拍摄条件筛掉的文件，不能在取消筛选时让它重新出现。
            sortedCandidates.removeAll { removed.contains($0.url.path) }
            onChange?()
            return
        }
        // 整批连续移走时，跳过其它被移走的项。删除末尾时退回最后一个保留的项目。
        func canSelect(_ item: MediaItem) -> Bool {
            (filters.isEmpty || !item.isDirectory) && !removed.contains(item.url.path)
        }
        selectionHint = items.dropFirst(first + 1).first(where: canSelect)?.url
            ?? items.prefix(first).last(where: canSelect)?.url
        resort()
        selectionHint = nil
    }

}
