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

/// The two browsers keep independent positions. Bound the history even if
/// scroll notifications arrive more often than directory transitions.
struct ScrollHistory {
    private var positions: [String: CGFloat] = [:]
    private var order: [String] = []

    subscript(_ key: String) -> CGFloat? {
        get { positions[key] }
        set {
            positions[key] = newValue
            if order.last == key && newValue != nil { return }
            order.removeAll { $0 == key }
            if newValue != nil { order.append(key) }
            if order.count > 64 { positions[order.removeFirst()] = nil }
        }
    }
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
        didSet { cachedDisplayable = nil; cachedStills = nil; visiblePositions = nil }
    }
    private var visiblePositions: [URL: Int]?
    /// 翻页、导航按钮和大图预读共用同一份索引。只在本清单真正需要翻页时构建。
    private var cachedStills: IndexSet?
    private var cachedDisplayable: IndexSet?
    // A full photo folder is one contiguous range. Mixed directories are
    // compressed into runs instead of appending 100,000 individual indices.
    private func indexes(matching include: (MediaItem) -> Bool) -> IndexSet {
        if items.count == listing.items.count, items.count == listing.files.photoCount {
            return IndexSet(items.indices)
        }
        var result = IndexSet()
        var start: Int?
        for i in items.indices {
            if include(items[i]) {
                if start == nil { start = i }
            } else if let lower = start {
                result.insert(integersIn: lower..<i)
                start = nil
            }
        }
        if let start { result.insert(integersIn: start..<items.count) }
        return result
    }

    var stillIndices: IndexSet {
        if let cachedStills { return cachedStills }
        let result = indexes(matching: { $0.isPhoto })
        cachedStills = result
        return result
    }
    var displayableIndices: IndexSet {
        if let cachedDisplayable { return cachedDisplayable }
        let result = indexes(matching: { $0.isDisplayable })
        cachedDisplayable = result
        return result
    }
    private(set) var selection = IndexSet()
    private(set) var volume: VolumeKind = .unknown
    private(set) var isLoading = false
    private(set) var loadError: String?
    private(set) var waitingForNetworkMount = false
    private var networkMount: String?
    var mountedNetworkPaths: () -> [String] = BrowserSession.networkMounts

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

    private var applyingFileOpen = false
    /// Finder may open a file hidden by the last filter. Reveal and select it
    /// in one operation, before resolving the incoming URLs to row numbers.
    func applyFiltersForFileOpen(_ value: PhotoFilters) {
        applyingFileOpen = true
        defer { applyingFileOpen = false }
        filters = value
    }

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
            refilter(reorder: true, typing: !newValue.isEmpty)
        }
    }

    var onWillFilter: (() -> Void)?
    var onWillChangeFiles: ((FileChange) -> Void)?
    var onChange: (() -> Void)?
    enum StatusKind {
        case opening, directory, directoryDone, directoryError, busy, cancelling, metadata, notice, zoom, error

        var isError: Bool { self == .directoryError || self == .error }
    }
    var onStatus: ((String, StatusKind) -> Void)?

    private let scanQueue = DispatchQueue(label: "PhotoBrowser.enumerate", qos: .userInitiated, attributes: .concurrent)
    private let tokenLock = NSLock()
    private var scanToken = 0
    private var activeScans: [Int: URL] = [:]
    private var rescanAfterLoading = false
    // SMB can reconnect in place, without a new mount notification. Coalesce
    // failures across the grid, list and detail into one directory verification.
    var onNetworkRecovery: ((Set<URL>) -> Void)?
    private var recoveryWork: DispatchWorkItem?
    private var recoveryDelay: TimeInterval = 1
    private var failedReads = Set<URL>()
    private var readAttempts: [URL: Int] = [:]
    private var recoveryPending = false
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
    private static let backgroundThreshold = 2048
    private let arrangeQueue = DispatchQueue(label: "RawGlance.arrange", qos: .userInitiated)
    private static let releaseQueue = DispatchQueue(label: "RawGlance.releaseListings", qos: .utility)
    private var arrangement: BlockOperation?
    var isArranging: Bool { arrangement != nil }

    private func cancelArrangement() {
        arrangement?.cancel()
        arrangement = nil
    }

    /// The grid, catalog and session share copy-on-write arrays. Let the last
    /// owner release a large outgoing snapshot after the current UI update.
    private func retireLargeListing() {
        guard listing.items.count >= Self.backgroundThreshold else { return }
        let old = (listing, items, sortedCandidates, visiblePositions)
        DispatchQueue.main.async {
            Self.releaseQueue.async { withExtendedLifetime(old) {} }
        }
    }

    private var listingGeneration = 0
    /// Only a full snapshot of this directory may be a starting point for file motion.
    private var hasCompleteListing = false
    private func setListing(_ next: Listing, removing dropped: [MediaItem]? = nil,
                            refreshing added: [MediaItem]? = nil) {
        cancelArrangement()
        retireLargeListing()
        listingGeneration &+= 1
        listing = next
        photoCatalog.replace(with: next.files, directory: directory, provisional: isLoading,
                             removing: dropped, refreshing: added)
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

    /// Deletions are in the previous order. Insertions and updates are in the new order.
    /// Both browsers use the same change set, regardless of who wrote the files.
    struct FileChange {
        // NSTableView allocates row-animation state for the whole batch, including
        // rows outside the viewport. Limit the effect, never the actual edit.
        static let animationLimit = 100
        let oldCount: Int
        var removed = IndexSet()
        var inserted = IndexSet()
        var updated = IndexSet()
        // The same path can belong to a new file. Keep both sides of the
        // update for metadata removal and selection safety after row shifts.
        var updatedBefore = IndexSet()
        var replaced = IndexSet()
        var newCount: Int { oldCount - removed.count + inserted.count }
        var count: Int { removed.count + inserted.count + updated.count }
        var structural: Bool { !removed.isEmpty || !inserted.isEmpty }
        var canAnimate: Bool { count <= Self.animationLimit }

        func mapSelection(_ current: IndexSet) -> IndexSet {
            var next = current
            for range in removed.rangeView.reversed() {
                next.remove(integersIn: range)
                next.shift(startingAt: range.upperBound, by: -range.count)
            }
            for range in inserted.rangeView {
                next.shift(startingAt: range.lowerBound, by: range.count)
            }
            next.subtract(replaced)
            return next
        }
    }

    /// The two lists already use the same sort. Merge them on the enumeration worker
    /// without building a map of the whole folder or touching the underlying files.
    private static func fileChange(from old: [MediaItem], to new: [MediaItem],
                                   order: ListingOrder, current: () -> Bool) -> FileChange? {
        var change = FileChange(oldCount: old.count)
        var i = 0, j = 0, checkpoint = 0
        while i < old.count && j < new.count {
            if i + j >= checkpoint {
                guard current() else { return nil }
                checkpoint = i + j + 1024
            }
            let left = old[i], right = new[j]
            if left.url == right.url {
                guard left.isDirectory == right.isDirectory else { return nil }
                if left != right {
                    change.updatedBefore.insert(i)
                    change.updated.insert(j)
                    if !SelectionSnapshot.sameIdentity(left, right) { change.replaced.insert(j) }
                }
                i += 1
                j += 1
            } else if order.precedes(left, right) {
                change.removed.insert(i)
                i += 1
            } else {
                change.inserted.insert(j)
                j += 1
            }
        }
        if i < old.count { change.removed.insert(integersIn: i..<old.count) }
        if j < new.count { change.inserted.insert(integersIn: j..<new.count) }
        guard change.count > 0 else { return nil }
        if !change.removed.isEmpty && !change.inserted.isEmpty {
            // A modified sort key can move an existing item. Never present that as a deletion.
            let departed = Set(change.removed.map { old[$0].url })
            guard !change.inserted.contains(where: { departed.contains(new[$0].url) }) else { return nil }
        }
        return change
    }
    /// 目录未筛选前的总条目数，用于在开启后缀筛选或搜索时显示「当前 / 总计」。
    var totalUnfilteredCount: Int { listing.items.count }
    var unfilteredItems: [MediaItem] { listing.items }

    var currentURL: URL? { current?.url }
    func item(at index: Int) -> MediaItem? { items.indices.contains(index) ? items[index] : nil }
    func index(of url: URL) -> Int? {
        if let index = selection.first, item(at: index)?.url == url { return index }
        if let visiblePositions { return visiblePositions[url] }
        return items.firstIndex { $0.url == url }
    }
    var selectedItems: [MediaItem] {
        if selection == IndexSet(items.indices) { return items }
        return selection.compactMap { items.indices.contains($0) ? items[$0] : nil }
    }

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

    /// A disabled or removed library immediately loses its listing, including
    /// stale snapshots, selection and pending publications from the old login.
    func closeLibrary() {
        guard directory?.isSSHLibrary == true else { return }
        cancelAddressCheck()
        _ = nextScanToken()
        cancelArrangement()
        resetRecovery()
        pendingScan = nil
        scanOrder = nil
        rescanAfterLoading = false
        rescanOnResume = false
        networkMount = nil
        directory = nil
        volume = .unknown
        pendingRename = nil
        selection = []
        isLoading = false
        loadError = nil
        apply([])
        onStatus?("", .directoryDone)
        onChange?()
    }

    func load(_ url: URL) {
        guard url.isFileURL || (url.sshRelativePath != nil && SSHLibraryStore.shared.library(for: url) != nil) else {
            onStatus?(SSHLibraryError.removed.localizedDescription, .directoryError)
            return
        }
        cancelAddressCheck()
        resetRecovery()
        hasCompleteListing = false
        networkMount = url.isFileURL ? Self.mount(containing: url, in: mountedNetworkPaths()) : nil
        let token = nextScanToken()
        directory = url
        pendingRename = nil
        selection = IndexSet()
        // 网络目录缓存先行（SWR）：本机内存已有清单时直接毫秒级铺上屏并开始取本机缩略图，
        // 超过保鲜期的部分交给后台静默核实 mtime，不再先清空成白墙干等 SMB 往返。
        // 大目录的后缀统计和排序跟随下方的后台扫描队列，即使命中内存清单也不占用主线程。
        if !SSHLibraryStore.shared.needsLiveFolder(url),
           let snapshot = DirectoryIndexCache.shared.memorySnapshot(for: url), snapshot.items.count <= 2048 {
            if snapshot.isFresh {
                pendingScan = nil
                isLoading = false
                loadError = nil
                volume = snapshot.volume
                apply(snapshot.items)
                hasCompleteListing = true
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
        volume = url.isSSHLibrary ? .network : .unknown
        apply([])
        beginScan(url, token: token, trustingCache: true)
    }

    /// A typed destination replaces the current directory only after it can be read.
    func loadAddress(_ url: URL, openingFiles: Bool = false, completion: @escaping (Result<Void, Error>) -> Void) {
        loadAddress(resolve: { url }, openingFiles: openingFiles) { completion($0.map { _ in () }) }
    }

    /// 路径含 ~、.. 或符号链接时，路径解析本身就可能等待文件系统。
    /// 解析和实际读取共用同一取消令牌；切走目录后两者都不能再提交。
    func loadAddress(resolve: @escaping @Sendable () -> URL?, openingFiles: Bool = false,
                     completion: @escaping (Result<URL, Error>) -> Void) {
        cancelAddressCheck()
        checkingAddress = true
        let token = addressToken
        let previousPath = directory?.browsingPath
        let priorSelection = selection
        let priorOrder = listingOrder()
        let priorFilters = filters
        let resetOrder = listingOrder(searchText: "")
        let check = BlockOperation()
        check.addExecutionBlock { [weak self, weak check] in
            let result = Result {
                guard let resolved = resolve() else { throw CocoaError(.fileReadInvalidFileName) }
                let url = resolved.browsingDirectoryURL
                let order = previousPath != url.browsingPath || openingFiles ? resetOrder : priorOrder
                let contents = try Self.readDirectory(url, order: order, trustingCache: false,
                                                      forceRescan: openingFiles, verifyCachedAccess: true,
                                                      shouldContinue: { check?.isCancelled == false })
                return (url, contents)
            }
            DispatchQueue.main.async {
                guard let self, self.checkingAddress, self.addressToken == token else { return }
                switch result {
                case .success(let (url, contents)):
                    let reset = previousPath != url.browsingPath || openingFiles
                    self.align(contents, resetSearch: reset,
                               current: { $0.checkingAddress && $0.addressToken == token }) { session, prepared in
                        session.checkingAddress = false
                        if openingFiles && (session.selection != priorSelection || session.listingOrder() != priorOrder ||
                                            session.filters != priorFilters) {
                            completion(.failure(CancellationError()))
                            return
                        }
                        _ = session.nextScanToken()
                        session.resetRecovery()
                        session.networkMount = url.isFileURL ? Self.mount(containing: url, in: session.mountedNetworkPaths()) : nil
                        session.pendingScan = nil
                        session.isLoading = false
                        session.directory = url
                        if reset {
                            session.pendingRename = nil
                            session.selection = []
                            session.searchQuery = ""
                        }
                        session.accept(prepared)
                        completion(.success(url))
                        session.onChange?()
                    }
                case .failure(let error):
                    self.checkingAddress = false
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
        cancelArrangement()
        recoveryWork?.cancel()
        recoveryWork = nil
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
    func invalidateWatchedListing() {
        guard let directory else { return }
        DirectoryIndexCache.shared.invalidateDirectory(directory)
        if isLoading { rescanAfterLoading = true }
    }

    func directoryDidChange() {
        guard directory != nil, !rescanAfterLoading else { return }
        invalidateWatchedListing()
        if !isLoading { refresh(forceRescan: true) }
    }

    private func resetRecovery() {
        waitingForNetworkMount = false
        recoveryWork?.cancel()
        recoveryWork = nil
        recoveryDelay = 1
        recoveryPending = false
        failedReads.removeAll()
        readAttempts.removeAll()
    }

    /// SMB can return EIO for stale handles even after the directory is readable
    /// again. Back off on transport errors, but never loop on a malformed image.
    func networkReadFailed(_ url: URL, error: Error) {
        if let limit = error as? MediaLimits.Limit, limit != .timedOut { return }
        if error is VideoPosterStore.UnsupportedContainer || error is CancellationError { return }
        guard !browsingSuspended, volume == .network,
              directory?.browsingPath == url.deletingLastPathComponent().browsingPath else { return }
        let attempts = readAttempts[url, default: 0]
        let transient = (error as? MediaLimits.Limit) == .timedOut ||
            Self.disconnected(error, network: true)
        guard attempts < (transient ? 8 : 1) else { return }
        failedReads.insert(url)
        scheduleRecovery()
    }

    /// The SMB client can abandon the mount after a long outage. Do not navigate
    /// into its empty local mount point or try to mount it with guessed credentials.
    private func waitForMissingMount() -> Bool {
        guard let networkMount, !mountedNetworkPaths().contains(networkMount) else { return false }
        if !waitingForNetworkMount {
            waitingForNetworkMount = true
            _ = nextScanToken()
            pendingScan = nil
            isLoading = false
            apply([])
            let message = L("网络共享已断开，请在访达中重新连接。")
            loadError = message
            onStatus?(message, .directoryError)
            onChange?()
        }
        scheduleRecovery()
        return true
    }

    private func scheduleRecovery() {
        guard !browsingSuspended, let directory, recoveryWork == nil else { return }
        recoveryPending = true
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.directory == directory, !self.browsingSuspended else { return }
            self.recoveryWork = nil
            // An ongoing scan will report success or schedule its own retry.
            guard !self.isLoading else { return }
            self.refresh(trustingCache: false, forceRescan: true)
        }
        recoveryWork = work
        let attempts = failedReads.map { readAttempts[$0, default: 0] }.max() ?? 0
        let delay = max(recoveryDelay, min(30, Double(1 << attempts)))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        if waitingForNetworkMount { recoveryDelay = min(30, recoveryDelay * 2) }
    }

    private func finishRecovery() {
        guard recoveryPending else { return }
        recoveryWork?.cancel()
        recoveryWork = nil
        recoveryPending = false
        recoveryDelay = 1
        let urls = failedReads
        failedReads.removeAll()
        guard volume == .network else { return }
        for url in urls { readAttempts[url, default: 0] += 1 }
        onNetworkRecovery?(urls)
    }

    private static func disconnected(_ error: Error, network: Bool) -> Bool {
        if network, SSHLibraryError.isConnectionFailure(error) { return true }
        let ns = error as NSError
        guard ns.domain == NSPOSIXErrorDomain else { return false }
        switch Int32(clamping: ns.code) {
        case EIO, ENXIO, ENODEV: return network
        case ENETDOWN, ENETUNREACH, ENETRESET, ECONNABORTED, ECONNRESET, ENOTCONN,
             ETIMEDOUT, ECONNREFUSED, EHOSTDOWN, EHOSTUNREACH, ESTALE: return true
        default: return false
        }
    }

    /// A user-requested reload must also unstick a failed image when the
    /// directory listing and file version themselves have not changed.
    func reloadFromDisk() {
        if !readAttempts.isEmpty {
            failedReads.formUnion(readAttempts.keys)
            readAttempts.removeAll()
            recoveryPending = true
        }
        refresh(trustingCache: false, forceRescan: true)
    }

    /// 切回应用只需跳过保鲜期再核对目录；已知写入或手动重新读取则完整枚举。
    func refresh(trustingCache: Bool = true, forceRescan: Bool = false) {
        guard let directory else { return }
        guard !browsingSuspended else {
            rescanOnResume = rescanOnResume || forceRescan
            return
        }
        guard !waitForMissingMount(), forceRescan || !isLoading else { return }
        let verify = forceRescan || waitingForNetworkMount
        waitingForNetworkMount = false
        let token = nextScanToken()
        beginScan(directory, token: token, trustingCache: trustingCache && !verify, forceRescan: verify)
    }

    private func beginScan(_ url: URL, token: Int, trustingCache: Bool, forceRescan: Bool = false) {
        isLoading = true; loadError = nil
        pendingScan = (url, token, trustingCache, forceRescan)
        onStatus?(items.isEmpty ? L("正在读取目录…") : L("正在后台核实目录…"), .directory)
        onChange?()
        dispatchScan()
    }

    /// MNT_NOWAIT uses the kernel's cached mount table without contacting a
    /// disconnected share. This is never a substitute for file identity checks.
    private static func networkMounts() -> [String] {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return [] }
        var mounts: [statfs] = Array(repeating: .init(), count: Int(count) + 4)
        let size = Int32(clamping: mounts.count * MemoryLayout<statfs>.stride)
        let found = getfsstat(&mounts, size, MNT_NOWAIT)
        guard found > 0 else { return [] }
        return mounts.prefix(Int(found)).compactMap { entry in
            guard entry.f_flags & UInt32(MNT_LOCAL) == 0 else { return nil }
            return withUnsafeBytes(of: entry.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
    }

    private static func mount(containing directory: URL, in mounts: [String]) -> String? {
        let path = directory.browsingPath
        return mounts.filter { $0 == "/" || path == $0 || path.hasPrefix($0 + "/") }.max { $0.count < $1.count }
    }

    /// A selected child of a local folder (e.g. /Volumes) can itself be a network mount.
    func containsNetworkFolder(_ folders: [URL]) -> Bool {
        if folders.contains(where: \.isSSHLibrary) { return true }
        let mounts = mountedNetworkPaths()
        return !mounts.isEmpty && folders.contains { Self.mount(containing: $0, in: mounts) != nil }
    }

    static func canStartScan(_ url: URL, active: [URL], networkMounts: @autoclosure () -> [String]) -> Bool {
        if active.count < 2 { return true }
        guard active.count == 2, !url.isSSHLibrary else { return false }
        let mounts = networkMounts()
        return mount(containing: url, in: mounts) == nil &&
            active.contains { $0.isSSHLibrary || mount(containing: $0, in: mounts) != nil }
    }

    /// An enumeration can span many toolbar changes. Only this small immutable
    /// value crosses the worker boundary. No callback waits on the main queue.
    private final class ScanOrder {
        private var order: ListingOrder
        private let lock = NSLock()
        init(_ order: ListingOrder) { self.order = order }
        var value: ListingOrder {
            get { lock.withLock { order } }
            set { lock.withLock { order = newValue } }
        }
    }
    private var scanOrder: ScanOrder?

    private func dispatchScan() {
        // Keep just the newest pending location and one bounded escape slot for
        // local browsing when old SMB reads are still waiting inside the kernel.
        guard let request = pendingScan, Self.canStartScan(request.url, active: Array(activeScans.values),
                                                            networkMounts: mountedNetworkPaths()) else { return }
        pendingScan = nil
        activeScans[request.token] = request.url
        let order = listingOrder()
        let demand = ScanOrder(order)
        scanOrder = demand
        let revision = listingRevision
        let generation = listingGeneration
        let initialFilters = filters
        let original = hasCompleteListing && !isArranging && listing.items.count >= Self.backgroundThreshold
            ? listing.items : nil
        let previous = hasCompleteListing && !isArranging && (onWillChangeFiles != nil || original != nil) ? items : nil
        // 现有清单可能已经包含用户选中的第几千张照片。重扫中不把它退回到首屏那一批。
        let needsInitialListing = listing.items.isEmpty && !hasCompleteListing
        scanQueue.async { [weak self] in
            var publishPartial = needsInitialListing
            var cachedPreview: (source: [MediaItem], read: DirectoryRead)?
            var lastLocalPrefix: TimeInterval?
            // 冷启动首次进曾访问过的网络目录（内存还没装入，但本机 SSD 有 plist）：
            // 先在 <1ms 内从本机 SSD 读出快照送上屏，再去跑 SMB 目录 mtime 校验。
            if needsInitialListing, request.trustingCache,
               let self, self.isScanCurrent(request.token),
               let snapshot = DirectoryIndexCache.shared.localSnapshot(for: request.url),
               !snapshot.isFresh, snapshot.volume == .network {
                // 旧快照覆盖整个目录。后来的首批数据只含少数条目，不能把用户刚选的照片挤掉。
                publishPartial = false
                let order = demand.value
                let preview = Listing(snapshot.items, order: order)
                let previewVisible = order.visibleItems(from: preview)
                cachedPreview = (snapshot.items, DirectoryRead(listing: preview, visible: previewVisible,
                                                              order: order, volume: snapshot.volume, cacheEntry: nil))
                DispatchQueue.main.async {
                    guard self.isScanCurrent(request.token), self.isLoading, self.items.isEmpty, order == self.listingOrder() else { return }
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
                    cachedPreview: cachedPreview,
                    demand: demand,
                    shouldContinue: { [weak self] in self?.isScanCurrent(request.token) == true },
                    onPartial: { [weak self] partialItems, volume in
                        guard publishPartial, let self, self.isScanCurrent(request.token) else { return }
                        let order = demand.value
                        // A fast local scan can enumerate tens of thousands of files
                        // before the first callback. Paint a useful first screen, then
                        // finish enumerating without repeatedly sorting the same prefix.
                        let first = lastLocalPrefix == nil
                        if volume == .local {
                            let now = ProcessInfo.processInfo.systemUptime
                            if let lastLocalPrefix, now - lastLocalPrefix < 1.5 { return }
                            lastLocalPrefix = now
                        }
                        let rows = volume == .local && first && partialItems.count > 2048
                            ? Array(partialItems.prefix(2048)) : partialItems
                        let partial = Listing(rows, order: order)
                        let partialVisible = order.visibleItems(from: partial)
                        let found = partialItems.count
                        DispatchQueue.main.async {
                            guard self.isScanCurrent(request.token), self.isLoading, order == self.listingOrder() else { return }
                            self.volume = volume
                            self.install(partial, orderedBy: order, visible: partialVisible)
                            self.onStatus?(L("正在读取目录（已发现 %@ 个项目）…", String(found)), .directory)
                            self.onChange?()
                        }
                    }
                )
            }
            let failedVolume: VolumeKind
            if case .failure(let error) = result, !(error is CancellationError),
               self?.isScanCurrent(request.token) == true { failedVolume = VolumeKind.of(request.url) }
            else { failedVolume = .unknown }
            let unchanged: Bool
            if let original, case .success(let contents) = result, contents.order == order {
                unchanged = original == contents.listing.items
            } else { unchanged = false }
            let change: FileChange?
            if !unchanged, let previous, !initialFilters.hasMetadata, case .success(let contents) = result, contents.order == order {
                change = Self.fileChange(from: previous, to: contents.visible, order: order) {
                    self?.isScanCurrent(request.token) == true
                }
            } else { change = nil }
            let canCompare = previous != nil
            DispatchQueue.main.async {
                guard let self else { return }
                self.activeScans[request.token] = nil
                defer { self.dispatchScan() }
                guard self.isScanCurrent(request.token), !self.waitForMissingMount() else { return }
                if self.rescanAfterLoading && self.hasCompleteListing {
                    // An edit or watcher event overtook this scan. Keep the
                    // last known listing rather than briefly resurrect deleted files.
                    self.finishScan(request.token, successful: false)
                    return
                }
                switch result {
                case .success(let contents):
                    self.align(contents, current: { $0.isScanCurrent(request.token) }) { session, prepared in
                        session.isLoading = false
                        let sameView = session.listingGeneration == generation && session.listingRevision == revision &&
                            session.listingOrder() == order && session.filters == initialFilters && session.volume == prepared.volume
                        if sameView, unchanged, session.pendingRename == nil, !session.isArranging {
                            // The worker compared every version. Keep the current catalog
                            // and selection; avoid two further full comparisons on the UI.
                            if !session.rescanAfterLoading, let entry = prepared.cacheEntry {
                                DirectoryIndexCache.shared.store(entry)
                            }
                            session.onStatus?("", .directoryDone)
                            DispatchQueue.main.async {
                                Self.releaseQueue.async { withExtendedLifetime(prepared) {} }
                            }
                        } else {
                            session.accept(prepared, store: !session.rescanAfterLoading, change: sameView ? change : nil,
                                           compareFiltered: canCompare && sameView && initialFilters.hasMetadata)
                        }
                        session.finishScan(request.token, successful: true)
                    }
                case .failure(let error):
                    self.isLoading = false
                    if !(error is CancellationError) {
                        let network = self.networkMount != nil || self.volume == .network ||
                            failedVolume == .network || self.recoveryPending
                        self.volume = failedVolume
                        self.apply([])
                        self.loadError = error.localizedDescription
                        self.onStatus?(L("目录不可用：") + error.localizedDescription, .directoryError)
                        if Self.disconnected(error, network: network) {
                            self.scheduleRecovery()
                            self.recoveryDelay = min(30, self.recoveryDelay * 2)
                        }
                    }
                    self.finishScan(request.token, successful: false)
                }
            }
        }
    }

    private func finishScan(_ token: Int, successful: Bool) {
        guard isScanCurrent(token) else { return }
        scanOrder = nil
        if rescanAfterLoading {
            refresh(forceRescan: true)
        } else {
            onChange?()
            if successful, isScanCurrent(token) { finishRecovery() }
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
                                      cachedPreview: (source: [MediaItem], read: DirectoryRead)? = nil,
                                      demand: ScanOrder? = nil,
                                      shouldContinue: () -> Bool = { true },
                                      onPartial: (([MediaItem], VolumeKind) -> Void)? = nil) throws -> DirectoryRead {
        guard shouldContinue() else { throw CancellationError() }
        guard url.isFileURL || (url.sshRelativePath != nil && SSHLibraryStore.shared.library(for: url) != nil) else {
            throw SSHLibraryError.removed
        }
        let cached = forceRescan || SSHLibraryStore.shared.needsLiveFolder(url)
            ? nil : DirectoryIndexCache.shared.listing(for: url, validate: trustingCache)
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
        let latest = demand?.value ?? order
        // A validated hit can reuse the already sorted provisional listing and
        // the same Array storage. Always complete the final catalog publication.
        if let cached, let cachedPreview, cachedPreview.read.order == latest,
           cachedPreview.read.volume == volume, cachedPreview.source == cached {
            return cachedPreview.read
        }
        let listing = Listing(items, order: latest)
        guard shouldContinue() else { throw CancellationError() }
        return DirectoryRead(listing: listing, visible: latest.visibleItems(from: listing, current: shouldContinue),
                             order: latest, volume: volume, cacheEntry: entry)
    }

    /// If the order changed during the final sort, keep the scan pending and
    /// realign that same snapshot asynchronously. No filesystem rescan.
    private func align(_ read: DirectoryRead, resetSearch: Bool = false,
                       current: @escaping (BrowserSession) -> Bool,
                       publish: @escaping (BrowserSession, DirectoryRead) -> Void) {
        guard current(self) else { return }
        let order = listingOrder(searchText: resetSearch ? "" : nil)
        guard read.listing.items.count >= Self.backgroundThreshold, order != read.order else {
            publish(self, read)
            return
        }
        arrangeQueue.async { [weak self] in
            var listing = read.listing
            listing.sort(using: order)
            let aligned = DirectoryRead(listing: listing, visible: order.visibleItems(from: listing),
                                        order: order, volume: read.volume, cacheEntry: read.cacheEntry)
            DispatchQueue.main.async {
                self?.align(aligned, resetSearch: resetSearch, current: current, publish: publish)
            }
        }
    }

    private func accept(_ contents: DirectoryRead, store: Bool = true, change: FileChange? = nil,
                        compareFiltered: Bool = false) {
        if store, let entry = contents.cacheEntry { DirectoryIndexCache.shared.store(entry) }
        loadError = nil
        volume = contents.volume
        let renamed = pendingRename
        pendingRename = nil
        if let change, renamed == nil, !isArranging, filters.isEmpty, contents.order.needle.isEmpty,
           contents.order == listingOrder(), listing.items.count >= Self.backgroundThreshold,
           change.oldCount == items.count, change.oldCount == listing.items.count,
           change.newCount == contents.listing.items.count, change.count <= 4096,
           change.removed.rangeView.count + change.inserted.rangeView.count <= 256 {
            // A verified merge knows which entries changed, including a single
            // edit at the far end of a large folder. Avoid scanning all rows again.
            let previous = change.removed.union(change.updatedBefore).compactMap {
                items[$0].canHavePhotoMetadata ? items[$0] : nil
            }
            let current = change.inserted.union(change.updated).compactMap {
                contents.visible[$0].canHavePhotoMetadata ? contents.visible[$0] : nil
            }
            setListing(contents.listing, removing: previous, refreshing: current)
            sortedCandidates = contents.visible
            if change.structural { onWillChangeFiles?(change) }
            publishRows(contents.visible, selection: change.mapSelection(selection),
                        replacements: change.structural ? nil : change.updated)
        } else {
            install(contents.listing, orderedBy: contents.order, visible: contents.visible, renamed: renamed,
                    change: change, compareFiltered: compareFiltered)
        }
        hasCompleteListing = true
        onStatus?("", .directoryDone)
    }

    private func apply(_ items: [MediaItem]) {
        hasCompleteListing = false
        let order = listingOrder()
        setListing(Listing(items, order: order))
        publish(order.visibleItems(from: listing))
    }

    /// A scan can outlive a toolbar change. Reuse its sorted result when only
    /// the filter changed, and always publish the user's latest order.
    private func install(_ prepared: Listing, orderedBy previous: ListingOrder, visible: [MediaItem],
                         renamed: (source: MediaItem, destination: URL)? = nil,
                         change: FileChange? = nil, compareFiltered: Bool = false) {
        let current = listingOrder()
        var prepared = prepared
        if previous.key != current.key || previous.ascending != current.ascending {
            prepared.sort(using: current)
        }
        setListing(prepared)
        let candidates = current == previous ? visible : current.visibleItems(from: listing)
        sortedCandidates = candidates
        let next = filtered(candidates)
        // Metadata matching belongs to the live catalog. Compare only its actual rows,
        // and only on a completed scan, never when the user changes a filter.
        let delta = compareFiltered ? Self.fileChange(from: items, to: next, order: current, current: { true }) : change
        if let delta, delta.structural, delta.oldCount == items.count, delta.newCount == next.count { onWillChangeFiles?(delta) }
        publishSelection(next, renamed: renamed)
    }

    // MARK: - Sorting and filtering

    private struct Listing {
        private(set) var items: [MediaItem]
        let files: PhotoCatalog.Files
        private(set) var suffixes: [String]
        private(set) var sortedBy: ListingOrder?
        let availableExtensions: [(suffix: String, count: Int)]

        /// Empty and removal-only lists are already ordered. New scans sort
        /// on the worker before any search or extension filter is applied.
        init(_ items: [MediaItem], order: ListingOrder? = nil) {
            self.items = order.map { items.sorted(by: $0.precedes) } ?? items
            sortedBy = order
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
            sortedBy = previous.sortedBy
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

        @discardableResult
        mutating func sort(using order: ListingOrder, current: () -> Bool = { true }) -> Bool {
            guard sortedBy?.key != order.key || sortedBy?.ascending != order.ascending else { return true }
            let precedes = order.precedes
            var comparisons = 0
            do {
                try items.sort { a, b in
                    comparisons += 1
                    if comparisons.isMultiple(of: 1024), !current() { throw CancellationError() }
                    return precedes(a, b)
                }
            } catch { return false }
            guard current() else { return false }
            suffixes = items.map(Self.suffix)
            sortedBy = order
            return true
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

        func visibleItems(from listing: Listing, current: () -> Bool = { true }) -> [MediaItem] {
            if extensions.isEmpty && needle.isEmpty { return listing.items }
            var result = [MediaItem]()
            for index in listing.items.indices {
                if index.isMultiple(of: 256), !current() { return [] }
                let item = listing.items[index]
                guard item.isDirectory || extensions.isEmpty || extensions.contains(listing.suffixes[index])
                    else { continue }
                guard needle.isEmpty ||
                    item.name.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                    else { continue }
                result.append(item)
            }
            return result
        }
    }

    private func listingOrder(searchText: String? = nil) -> ListingOrder {
        ListingOrder(key: sortKey, ascending: ascending, extensions: selectedExtensions,
                     needle: (searchText ?? searchQuery).trimmingCharacters(in: .whitespaces))
    }

    private func resort() {
        if arrangeInBackground(filtering: false) { return }
        let order = listingOrder()
        listing.sort(using: order)
        publish(order.visibleItems(from: listing))
        onChange?()
    }

    /// 在替换旧清单和选区之前读取可见位置。排序、目录导航和删除仍走各自的逻辑。
    private func refilter(reorder: Bool = false, metadataUpdate: Bool = false, typing: Bool = false) {
        if arrangeInBackground(filtering: true, typing: typing, metadataUpdate: metadataUpdate) { return }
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

    /// A projection does not own selection or scrolling. Capture both again
    /// when installing if the user selected or scrolled during background work.
    private func arrangeInBackground(filtering: Bool, typing: Bool = false, metadataUpdate: Bool = false) -> Bool {
        cancelArrangement()
        scanOrder?.value = listingOrder()
        guard !applyingFileOpen, listing.items.count >= Self.backgroundThreshold, !browsingSuspended
        else { return false }
        let order = listingOrder(), source = listing, before = items, selected = selection
        let filter = filters, metadata = filter.hasMetadata ? photoCatalog.filterValues : [:]
        let work = BlockOperation()
        arrangement = work
        work.addExecutionBlock { [weak self, weak work] in
            guard let work else { return }
            var prepared = source
            guard prepared.sort(using: order, current: { !work.isCancelled }) else { return }
            let candidates = order.visibleItems(from: prepared) { !work.isCancelled }
            guard !work.isCancelled else { return }
            let next = !filter.hasMetadata ? candidates : candidates.filter {
                $0.isDirectory || ($0.isPhoto && filter.matches(metadata[$0.url]))
            }
            guard !work.isCancelled else { return }
            let changed = next != before
            var positions = [URL: Int]()
            var matches = IndexSet()
            if changed {
                positions.reserveCapacity(next.count)
                for (index, item) in next.enumerated() {
                    if index.isMultiple(of: 1024), work.isCancelled { return }
                    positions[item.url] = index
                }
                let snapshot = SelectionSnapshot(selected.map { before[$0] })
                matches = snapshot.matches(in: next, positions: positions)
            }
            guard !work.isCancelled else { return }
            DispatchQueue.main.async { [weak self, prepared, positions, matches] in
                guard let self, self.arrangement === work, !work.isCancelled else { return }
                self.arrangement = nil
                self.retireLargeListing()
                self.listing = prepared
                self.sortedCandidates = candidates
                if changed {
                    if filtering { self.onWillFilter?() }
                    let resolved = self.selection == selected ? matches
                        : SelectionSnapshot(self.selectedItems).matches(in: next, positions: positions)
                    self.publishRows(next, selection: resolved, positions: positions)
                }
                if changed || !metadataUpdate { self.onChange?() }
            }
        }
        // Only the latest task is retained during typing. A cancelled delayed
        // block must not keep an entire previous folder alive.
        arrangeQueue.asyncAfter(deadline: .now() + (typing ? 0.12 : 0)) { [weak work] in
            guard let work, !work.isCancelled else { return }
            work.start()
        }
        return true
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
                $0.isPhoto && $0.name.hasPrefix(stem) && ($0.name as NSString).deletingPathExtension == stem
            }) { return sibling }
        }
        // 按筛选前的顺序向两侧查找，距离相同时优先下一项。
        let positions = visiblePositions ?? Dictionary(items.indices.map { (items[$0].url, $0) },
                                                        uniquingKeysWith: { first, _ in first })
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
        private var originalRows: (items: [MediaItem], rows: IndexSet, revision: Int)?

        /// Park a large selection during detail without building a dictionary
        /// of every file unless the directory has actually changed.
        init(items: [MediaItem], rows: IndexSet, revision: Int) {
            originalRows = (items, rows, revision)
        }

        private mutating func resolveRows() {
            guard let saved = originalRows else { return }
            originals.reserveCapacity(saved.rows.count)
            for row in saved.rows where saved.items.indices.contains(row) {
                let item = saved.items[row]
                originals[item.url] = item
            }
            originalRows = nil
        }

        init(_ selected: [MediaItem], renamed: (source: MediaItem, destination: URL)? = nil) {
            originals.reserveCapacity(selected.count)
            for item in selected {
                let url = renamed.flatMap { $0.source == item ? $0.destination : nil } ?? item.url
                originals[url] = item
            }
        }

        mutating func followRename(_ change: FileOperations.Reversal) {
            guard change.destination != nil else { return }
            resolveRows()
            guard let old = change.destination, let original = originals.removeValue(forKey: old) else { return }
            originals[change.source] = original
        }

        static func sameIdentity(_ original: MediaItem, _ item: MediaItem) -> Bool {
            guard original.isDirectory == item.isDirectory, original.created == item.created else { return false }
            if original.fileID != 0 && item.fileID != 0 { return original.fileID == item.fileID }
            // SMB may omit stable file IDs. Use the enumerated size and time.
            return original.modified == item.modified && original.size == item.size
        }

        func matches(in items: [MediaItem], positions: [URL: Int]? = nil, revision: Int? = nil) -> IndexSet {
            if let saved = originalRows {
                if saved.revision == revision { return saved.rows }
                var resolved = self
                resolved.resolveRows()
                return resolved.matches(in: items, positions: positions)
            }
            guard !originals.isEmpty else { return [] }
            func matches(_ index: Int) -> Bool {
                let item = items[index]
                guard let original = originals[item.url] else { return false }
                return Self.sameIdentity(original, item)
            }
            if let positions, originals.count < items.count / 4 {
                return IndexSet(originals.keys.compactMap { positions[$0] }.filter(matches))
            }
            return IndexSet(items.indices.filter(matches))
        }
    }

    /// Publishing a directory, filter or refresh must never give an unselected
    /// item an implicit target for copy, move or delete.
    private func publishSelection(_ visible: [MediaItem], renamed: (source: MediaItem, destination: URL)? = nil,
                                  afterRemoval next: URL? = nil) {
        guard items != visible else { return }
        let previous = SelectionSnapshot(selectedItems, renamed: renamed)
        publishRows(visible, selection: previous.matches(in: visible), replacements: changedVersions(in: visible))
        if selection.isEmpty, let next, let index = visible.firstIndex(where: { $0.url == next }) {
            // Only a deliberate removal may advance to the adjacent item.
            selection = IndexSet(integer: index)
        }
    }

    private func publishRows(_ visible: [MediaItem], selection: IndexSet, positions: [URL: Int]? = nil,
                             replacements: IndexSet? = nil) {
        replacementRows = replacements
        listingRevision += 1
        readAttempts.removeAll()
        items = visible
        visiblePositions = positions
        self.selection = selection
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

    #if STANDALONE_UI_TEST
    /// Used only by the standalone fixture with a private trash directory.
    func moveSelectionToTrash(completion: (() -> Void)? = nil) {
        let urls = selectedItems.map(\.url)
        guard directory?.isSSHLibrary != true, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { completion?(); return }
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
        guard directory?.isSSHLibrary != true, destination.isFileURL, urls.allSatisfy(\.isFileURL) else { return 0 }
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

    #endif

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
            if directory?.browsingPath == target.deletingLastPathComponent().browsingPath {
                followRename(change)
                refresh(trustingCache: false, forceRescan: true)
            }
            onStatus?(L("已%@「%@」", edit.verb, target.lastPathComponent), .notice)
            return true
        }
    }

    func followRename(_ inverse: FileOperations.Reversal) {
        guard let old = inverse.destination else { return }
        followRename(from: old, to: inverse.source)
    }

    func followRename(from old: URL, to target: URL) {
        if let previous = pendingRename, previous.destination == old {
            pendingRename = (previous.source, target)
            return
        }
        guard let index = index(of: old),
              selection.contains(index), let item = item(at: index) else { return }
        pendingRename = (item, target)
    }

    private func submitEdit(_ edit: Edit) {
        onStatus?(L("正在%@…", edit.verb), .busy)
        fileOperations.performEdit(edit.apply) { [weak self] result in
            self?.finishEdit(edit, result: result)
        }
    }

    func renameInBackground(_ item: MediaItem, to name: String) {
        guard directory?.isSSHLibrary != true, item.url.isFileURL,
              name.trimmingCharacters(in: .whitespacesAndNewlines) != item.name else { return }
        submitEdit(.rename(item, name))
    }

    func createFolderInBackground(named name: String, in directory: URL) {
        guard self.directory?.isSSHLibrary != true, directory.isFileURL else { return }
        submitEdit(.createFolder(directory, name))
    }

    #if DEBUG || STANDALONE_UI_TEST
    // Synchronous fixture entry points. The release application submits edits
    // through FileOperations for cancellation, history and shutdown handling.
    @discardableResult
    func rename(_ item: MediaItem, to newName: String) -> Bool {
        guard directory?.isSSHLibrary != true, item.url.isFileURL,
              newName.trimmingCharacters(in: .whitespacesAndNewlines) != item.name else { return false }
        let edit = Edit.rename(item, newName)
        return finishEdit(edit, result: Result { try edit.apply() })
    }

    func createFolder(named name: String = L("新建文件夹")) {
        guard let directory, directory.isFileURL else { return }
        let edit = Edit.createFolder(directory, name)
        finishEdit(edit, result: Result { try edit.apply() })
    }

    #endif

    private func removeFromListing(_ urls: [URL]) {
        // 只为可能命中的文件解析完整路径。后台任务完成时用户可能已换目录。
        let names = Set(urls.map(\.lastPathComponent))
        let paths = Set(urls.map(\.browsingPath))
        func removed(_ item: MediaItem) -> Bool { names.contains(item.name) && paths.contains(item.url.browsingPath) }
        var rows = IndexSet()
        for (index, item) in listing.items.enumerated() where removed(item) {
            rows.insert(index)
            if rows.count == paths.count { break }
        }
        guard !rows.isEmpty else { return }
        if isLoading { rescanAfterLoading = true }
        let visibleRows = items.count == listing.items.count ? rows : IndexSet(items.indices.filter { removed(items[$0]) })
        if !visibleRows.isEmpty {
            onWillChangeFiles?(FileChange(oldCount: items.count, removed: visibleRows))
        }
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
        let arranging = isArranging
        setListing(Listing(listing, removing: rows, dropped: dropped), removing: dropped)
        if complete { sortedCandidates = listing.items }
        else { sortedCandidates.removeAll(where: removed) }
        publishSelection(filtered(sortedCandidates), afterRemoval: next)
        if arranging { refilter(reorder: true) }
        onChange?()
    }

}
