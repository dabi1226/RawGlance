import AppKit
import PhotoBrowserCore

/// Both rectangles are in the transition container's coordinates. In a square
/// tile the full image extends beyond the rounded, visible frame.
struct BrowserTransitionSource {
    let image: CGImage
    let frame: CGRect
    let imageFrame: CGRect
    let cornerRadius: CGFloat

    static func imageRect(for image: CGImage, in bounds: CGRect, fill: Bool) -> CGRect {
        let x = bounds.width / CGFloat(image.width)
        let y = bounds.height / CGFloat(image.height)
        let scale = fill ? max(x, y) : min(x, y)
        let width = CGFloat(image.width) * scale
        let height = CGFloat(image.height) * scale
        return CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
    }

    @MainActor
    static func viewport(of scroll: NSScrollView, in container: NSView) -> CGRect {
        let clip = scroll.contentView
        let insets = clip.contentInsets
        var rect = clip.bounds
        rect.origin.y += clip.isFlipped ? insets.top : insets.bottom
        rect.size.height = max(0, rect.height - insets.top - insets.bottom)
        return clip.convert(rect, to: container)
    }

    func clipped(to viewport: CGRect) -> BrowserTransitionSource? {
        let visible = frame.intersection(viewport)
        guard !visible.isEmpty, !imageFrame.isEmpty else { return nil }
        return BrowserTransitionSource(image: image, frame: visible, imageFrame: imageFrame,
                                       cornerRadius: min(cornerRadius, min(visible.width, visible.height) / 2))
    }
}

/// If a short table ends before the clip view, route the remaining blank
/// area to the table as well. Leave the header and both scrollers alone.
private final class MediaListScrollView: NSScrollView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        guard hit === contentView, let table = documentView as? FinderListTableView,
              table.isBelowLastRow(table.convert(point, from: superview)) else { return hit }
        return table
    }
}

/// AppKit tracks clicks, double-clicks, vertical selection and horizontal
/// drags starting on a row. Only gestures originating below the rows are ours.
final class FinderListTableView: NSTableView {
    private struct BlankDrag {
        let origin: NSPoint
        let original: IndexSet
        let flags: NSEvent.ModifierFlags
        var pointer: NSPoint
        var moved = false
    }

    private var blankDrag: BlankDrag?
    private var edgeTimer: Timer?
    private var cancelled = false
    var isSelectingFromBlank: Bool { blankDrag != nil }
    var onCommitSelection: ((IndexSet) -> Void)?

    fileprivate func isBelowLastRow(_ point: NSPoint) -> Bool {
        numberOfRows == 0 || point.y >= rect(ofRow: numberOfRows - 1).maxY
    }

    override func mouseDown(with event: NSEvent) {
        cancelBlankSelection()
        cancelled = false
        let local = convert(event.locationInWindow, from: nil)
        guard isBelowLastRow(local) else { return super.mouseDown(with: event) }
        window?.makeFirstResponder(self)
        blankDrag = BlankDrag(origin: event.locationInWindow, original: selectedRowIndexes,
                              flags: event.modifierFlags, pointer: event.locationInWindow)
    }

    override func mouseDragged(with event: NSEvent) {
        guard !cancelled else { return }
        guard blankDrag != nil else { return super.mouseDragged(with: event) }
        updatePointer(event.locationInWindow)
        guard blankDrag?.moved == true else { return }
        previewSelection()
        if edgeStep == 0 {
            stopAutoscroll()
        } else if edgeTimer == nil {
            let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated {
                    guard let self else { timer.invalidate(); return }
                    self.scrollWhileDragging()
                }
            }
            edgeTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard !cancelled else { cancelled = false; return }
        guard blankDrag != nil else { return super.mouseUp(with: event) }
        stopAutoscroll()
        updatePointer(event.locationInWindow)
        if blankDrag?.moved == true { previewSelection() }
        else { deselectAll(nil) }
        blankDrag = nil
        onCommitSelection?(selectedRowIndexes)
    }

    private func updatePointer(_ point: NSPoint) {
        guard var drag = blankDrag else { return }
        drag.pointer = point
        drag.moved = drag.moved || hypot(point.x - drag.origin.x, point.y - drag.origin.y) >= 3
        blankDrag = drag
    }

    /// Compute from the initial selection every time. Scrolling changes the
    /// document point under a stationary cursor, never the last-row anchor.
    private func previewSelection() {
        guard let drag = blankDrag, numberOfRows > 0 else { return }
        let y = max(0, convert(drag.pointer, from: nil).y)
        let end = rect(ofRow: numberOfRows - 1).maxY
        let range = rows(in: NSRect(x: bounds.midX, y: y, width: 1, height: max(0, end - y)))
        let next: IndexSet
        if range.length == 0 {
            next = drag.original
        } else {
            let hits = IndexSet(integersIn: range.location..<numberOfRows)
            if drag.flags.contains(.command) { next = drag.original.symmetricDifference(hits) }
            else if drag.flags.contains(.shift) { next = drag.original.union(hits) }
            else { next = hits }
        }
        if selectedRowIndexes != next { selectRowIndexes(next, byExtendingSelection: false) }
    }

    private var edgeStep: CGFloat {
        guard let drag = blankDrag, let scroll = enclosingScrollView else { return 0 }
        let visible = BrowserTransitionSource.viewport(of: scroll, in: self)
        let y = convert(drag.pointer, from: nil).y
        let edge = min(18, visible.height / 4)
        if y < visible.minY + edge { return max(-rowHeight * 2, y - visible.minY - edge) }
        if y > visible.maxY - edge { return min(rowHeight * 2, y - visible.maxY + edge) }
        return 0
    }

    private func scrollWhileDragging() {
        let delta = edgeStep
        guard delta != 0, let scroll = enclosingScrollView else { stopAutoscroll(); return }
        let clip = scroll.contentView
        let target = clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 0, dy: delta))
        guard target.minY != clip.bounds.minY else { stopAutoscroll(); return }
        clip.scroll(to: target.origin)
        scroll.reflectScrolledClipView(clip)
        previewSelection()
    }

    private func stopAutoscroll() {
        edgeTimer?.invalidate()
        edgeTimer = nil
    }

    @discardableResult
    func cancelBlankSelection() -> Bool {
        guard let drag = blankDrag else { return false }
        stopAutoscroll()
        selectRowIndexes(drag.original.intersection(IndexSet(integersIn: 0..<numberOfRows)), byExtendingSelection: false)
        blankDrag = nil
        cancelled = true
        return true
    }

    override func cancelOperation(_ sender: Any?) {
        if !cancelBlankSelection() { super.cancelOperation(sender) }
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        cancelBlankSelection()
        return true
    }
}

final class MediaListViewController: NSViewController {
    private let session: BrowserSession
    let table = FinderListTableView()
    private let scroll = MediaListScrollView()
    private(set) lazy var thumbnails: ThumbnailPipeline = {
        let pipeline = ThumbnailPipeline(
            maxPixelSize: ThumbnailTier.small.pixels,
            memoryBudget: ThumbnailMemoryStore.preferredMemoryBudget.listBytes,
            boundedDecode: { url, edge in
                if MediaKind(extension: url.pathExtension) == .video {
                    let poster = try VideoPosterStore.shared.poster(for: url, maxPixelSize: edge)
                    return ThumbnailResult(image: poster.image, source: .full, bytesRead: 0,
                        sourceDimensions: (Int(poster.info.pixelSize.width), Int(poster.info.pixelSize.height)))
                }
                return try ThumbnailDecoder.decode(url: url, maxPixelSize: edge, satisfies: edge)
            },
            quickDecode: { url, edge in
                guard MediaKind(extension: url.pathExtension) != .video else { return nil }
                return try ThumbnailDecoder.decodeQuickly(url: url, maxPixelSize: edge, minimumEdge: 48)
            },
            upgradesThumbnails: false
        )
        pipeline.metadataCache = .shared
        pipeline.cancellableBoundedDecode = { [weak self] url, edge, knownSize, shouldContinue in
            if MediaKind(extension: url.pathExtension) == .video {
                let poster = try VideoPosterStore.shared.poster(for: url, maxPixelSize: edge, shouldContinue: shouldContinue)
                return ThumbnailResult(image: poster.image, source: .full, bytesRead: 0,
                    sourceDimensions: (Int(poster.info.pixelSize.width), Int(poster.info.pixelSize.height)))
            }
            let budget = self?.session.volume == .network
                ? ThumbnailDecoder.networkReadBudget
                : ThumbnailDecoder.defaultReadBudget
            return try ThumbnailDecoder.decode(url: url, maxPixelSize: edge, readBudget: budget,
                                               satisfies: edge, knownFileSize: knownSize,
                                               shouldContinue: shouldContinue)
        }
        pipeline.cancellableQuickDecode = { [weak self] url, edge, knownSize, shouldContinue in
            guard MediaKind(extension: url.pathExtension) != .video else { return nil }
            let budget = self?.session.volume == .network
                ? ThumbnailDecoder.networkReadBudget
                : ThumbnailDecoder.defaultReadBudget
            return try ThumbnailDecoder.decodeQuickly(url: url, maxPixelSize: edge, readBudget: budget,
                                                      minimumEdge: 48, knownFileSize: knownSize,
                                                      shouldContinue: shouldContinue)
        }
        return pipeline
    }()

    private var drawnPixels = 0
    private var columns: [SortKey: NSTableColumn] = [:]
    private var isActive = false
    private var suppressSelectionCallback = false
    private var suppressSortCallback = false
    var menuProvider: ((MediaItem?) -> NSMenu?)?
    weak var browser: BrowserController?

    private var loadedRevision = -1
    private var renderedRevision = -1
    private var scrollOffsets: [String: CGFloat] = [:]
    private var scrollOffsetKey: String?
    /// 只在真正进入某目录时恢复一次历史偏移；同一目录内排序或筛选绝不乱跳视口。
    private var restoredDirectoryKey: String?

    init(session: BrowserSession) {
        self.session = session
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func thumbnail(at index: Int) -> CGImage? {
        guard let item = session.item(at: index) else { return nil }
        return cachedRowThumbnail(for: item, index: index)
    }

    // 共享池按路径和版本复用排序前的像素，避免额外强持有数千张大图而绕开内存上限。
    private func cachedRowThumbnail(for item: MediaItem, index: Int) -> CGImage? {
        ThumbnailMemoryStore.shared.preview(
            url: item.url,
            version: (item.size, item.modifiedInterval),
            edge: max(48, drawnPixels)
        )?.image ?? thumbnails.preview(at: index, matching: item)?.image
    }

    func clearCachedPreviews() {
        thumbnails.reset(items: session.items)
        lastLayoutRevision = -1
        renderedRevision = -1
    }

    private func updateThumbnailTarget() {
        drawnPixels = Int(max(22, table.rowHeight - 6) * (view.window?.backingScaleFactor ?? 2))
        thumbnails.targetPixelSize = drawnPixels
    }

    override func loadView() {
        let container = NSView()
        view = container
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.drawsBackground = true
        scroll.backgroundColor = Theme.canvas
        scroll.autohidesScrollers = true

        table.translatesAutoresizingMaskIntoConstraints = false
        table.dataSource = self
        table.delegate = self
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        // 关键：让垂直按下拖动做访达式连续滑选多选，水平拖动已选行才触发拖出文件。
        table.verticalMotionCanBeginDrag = false
        table.usesAlternatingRowBackgroundColors = true
        table.backgroundColor = Theme.canvas
        table.gridStyleMask = []
        table.rowHeight = 28
        table.intercellSpacing = NSSize(width: 8, height: 0)
        table.style = .inset
        table.usesAutomaticRowHeights = false
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.target = self
        table.doubleAction = #selector(doubleClicked)
        table.onCommitSelection = { [weak self] in self?.session.setSelection($0) }
        table.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
        table.setDraggingSourceOperationMask([.copy], forLocal: false)
        table.registerForDraggedTypes(MediaDrag.pasteboardTypes)
        menuProvider = { [weak self] item in
            guard let self, let browser = self.browser else { return nil }
            return MediaContextMenu.make(browser: browser, clickedItem: item)
        }
        table.allowsColumnReordering = true
        table.allowsColumnResizing = true
        table.headerView = NSTableHeaderView()

        // 按访达列表的列顺序排布：名称、修改日期、大小（右对齐）、种类、创建日期。
        for key in [SortKey.name, .dateModified, .size, .kind, .dateCreated] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("\(key.rawValue)"))
            column.title = key.title
            column.sortDescriptorPrototype = NSSortDescriptor(key: "\(key.rawValue)", ascending: key.ascendingByDefault)
            switch key {
            case .name:
                column.width = 340
                column.minWidth = 160
                column.resizingMask = [.autoresizingMask, .userResizingMask]
            case .size:
                column.width = 104
                column.minWidth = 76
                column.headerCell.alignment = .right
                column.resizingMask = .userResizingMask
            case .kind:
                column.width = 92
                column.minWidth = 64
                column.resizingMask = .userResizingMask
            case .dateModified, .dateCreated:
                column.width = 144
                column.minWidth = 110
                column.resizingMask = .userResizingMask
            }
            table.addTableColumn(column)
            columns[key] = column
        }
        syncSortIndicator()

        scroll.documentView = table
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled),
            name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(windowLostFocus(_:)), name: name, object: nil)
        }
        container.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: container.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
    }

    private var lastLayoutVisibleRange = NSRange(location: NSNotFound, length: 0)
    private var lastLayoutRevision = -1

    override func viewDidLayout() {
        super.viewDidLayout()
        updateThumbnailTarget()
        guard !thumbnails.isPausedForTesting else { return }
        let range = table.rows(in: scroll.contentView.bounds)
        if lastLayoutRevision != loadedRevision || lastLayoutVisibleRange != range {
            lastLayoutRevision = loadedRevision
            lastLayoutVisibleRange = range
            requestVisibleThumbnails()
        }
    }

    private var minimumOffset: CGFloat { -scroll.contentView.contentInsets.top }
    private var currentOffset: CGFloat { scroll.contentView.bounds.minY }

    @objc private func scrolled() {
        guard isActive else { return }
        if let key = restoredDirectoryKey, !key.isEmpty, !session.items.isEmpty, !session.isLoading {
            if currentOffset > minimumOffset + 1 {
                scrollOffsets[key] = currentOffset
            } else {
                scrollOffsets.removeValue(forKey: key)
            }
        }
        thumbnails.notifyUserInteraction()
        requestVisibleThumbnails()
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func windowLostFocus(_ note: Notification) {
        if (note.object as? NSWindow) === table.window { table.cancelBlankSelection() }
    }

    @objc private func doubleClicked() {
        let row = table.clickedRow
        guard row >= 0 else { return }
        openItem(at: row)
    }

    func openItem(at row: Int) {
        guard let item = session.item(at: row) else { return }
        browser?.activateItem(item)
    }

    // MARK: - Thumbnail scheduling

    func setLoadingAllowed(_ allowed: Bool) {
        if !allowed { table.cancelBlankSelection() }
        let becameVisible = allowed && !isActive
        isActive = allowed
        thumbnails.setPaused(!allowed)
        if becameVisible { refreshLiveBadges() }
        if allowed { requestVisibleThumbnails() }
    }

    func requestVisibleThumbnails() {
        guard isActive else { return }
        let range = table.rows(in: scroll.contentView.bounds)
        guard range.length > 0 else { return }
        let visible = range.location..<(range.location + range.length)
        let first = max(0, range.location - 12)
        let last = min(session.items.count - 1, range.location + range.length + 24)
        guard last >= first else { return }
        let needed = visibleFirstOrder(visible: Array(visible), lower: first, upper: last).filter { index in
            guard let item = session.item(at: index), !item.isDirectory, item.kind.hasPoster else { return false }
            return cachedRowThumbnail(for: item, index: index) == nil
        }
        thumbnails.request(indices: needed, visibleCount: needed.prefix(while: visible.contains).count)
    }

    var numberOfRowsForTesting: Int { table.numberOfRows }
    var scrollOffsetForTesting: CGFloat { scroll.contentView.bounds.minY }
    var topScrollOffsetForTesting: CGFloat { minimumOffset }

    func scrollToTopForTesting() {
        scroll.contentView.scroll(to: NSPoint(x: 0, y: minimumOffset))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    func scrollToOffsetForTesting(_ y: CGFloat) {
        let maxOffset = max(minimumOffset, table.frame.height - scroll.contentView.bounds.height)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: min(max(minimumOffset, y), maxOffset)))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    private func rememberScrollOffset() {
        guard let key = scrollOffsetKey, !key.isEmpty else { return }
        if currentOffset > minimumOffset + 1 {
            scrollOffsets[key] = currentOffset
            if scrollOffsets.count > 64, let oldest = scrollOffsets.keys.first {
                scrollOffsets.removeValue(forKey: oldest)
            }
        } else {
            scrollOffsets.removeValue(forKey: key)
        }
    }

    private func restoreScrollOffsetIfNeeded() {
        let key = session.directory?.standardizedFileURL.path ?? ""
        if key != restoredDirectoryKey {
            scrollOffsetKey = key
        }
        guard !session.items.isEmpty, isViewLoaded else { return }
        guard restoredDirectoryKey != key else { return }
        restoredDirectoryKey = key
        table.layoutSubtreeIfNeeded()
        if let saved = scrollOffsets[key], saved > minimumOffset + 1 {
            let maxOffset = max(minimumOffset, table.frame.height - scroll.contentView.bounds.height)
            let target = min(saved, maxOffset)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: target))
            scroll.reflectScrolledClipView(scroll.contentView)
        } else if abs(currentOffset - minimumOffset) > 0.5 {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: minimumOffset))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    private func syncSortIndicator() {
        guard isViewLoaded else { return }
        let expected = NSSortDescriptor(key: "\(session.sortKey.rawValue)", ascending: session.ascending)
        if let current = table.sortDescriptors.first,
           current.key == expected.key,
           current.ascending == expected.ascending {
            return
        }
        suppressSortCallback = true
        table.sortDescriptors = [expected]
        suppressSortCallback = false
    }

    func updateFiles() {
        let currentKey = session.directory?.standardizedFileURL.path ?? ""
        let changingDirectory = scrollOffsetKey != nil && scrollOffsetKey != currentKey
        if changingDirectory || loadedRevision != session.listingRevision { table.cancelBlankSelection() }
        if changingDirectory {
            rememberScrollOffset()
            restoredDirectoryKey = nil
        }
        guard loadedRevision != session.listingRevision else { return }
        loadedRevision = session.listingRevision
        thumbnails.reset(items: session.items)
    }

    func reload() {
        updateFiles()
        syncSortIndicator()
        let listingChanged = renderedRevision != session.listingRevision
        if listingChanged {
            renderedRevision = session.listingRevision
            // 访达排序原则：重排列表绝不拽走当前滚动视口（停在顶部点大小正/反序永远稳稳停在顶部）。
            let preservedOrigin = scroll.contentView.bounds.origin
            let isSameDirectory = restoredDirectoryKey == (session.directory?.standardizedFileURL.path ?? "")
            suppressSelectionCallback = true
            table.reloadData()
            suppressSelectionCallback = false
            if isSameDirectory {
                scroll.contentView.scroll(to: preservedOrigin)
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
        if !table.isSelectingFromBlank {
            suppressSelectionCallback = true
            table.selectRowIndexes(session.selection, byExtendingSelection: false)
            suppressSelectionCallback = false
        }
        restoreScrollOffsetIfNeeded()
        requestVisibleThumbnails()
    }

    func scrollToSelection() {
        guard let index = session.selection.first else { return }
        revealItem(at: index)
    }

    /// The photo visited in detail can differ from the first item in a restored multiselection.
    func revealItem(at index: Int) {
        guard session.items.indices.contains(index), index < table.numberOfRows else { return }
        let viewport = BrowserTransitionSource.viewport(of: scroll, in: table)
        guard !table.rect(ofRow: index).intersects(viewport) else { return }
        table.scrollRowToVisible(index)
        table.layoutSubtreeIfNeeded()
    }

    func transitionSource(at index: Int, in container: NSView, fallback: CGImage? = nil) -> BrowserTransitionSource? {
        guard let item = session.item(at: index), item.isDisplayable, index < table.numberOfRows,
              let window = table.window, container.window === window else { return nil }
        let column = table.column(withIdentifier: NSUserInterfaceItemIdentifier("\(SortKey.name.rawValue)"))
        guard column >= 0, let cell = table.view(atColumn: column, row: index, makeIfNecessary: false) as? MediaNameCell
        else { return nil }
        let viewport = BrowserTransitionSource.viewport(of: scroll, in: container)
        return cell.transitionSource(for: item.url, in: container, fallback: fallback)?.clipped(to: viewport)
    }

    func refreshLiveBadges() {
        guard isViewLoaded, view.window != nil else { return }
        let column = table.column(withIdentifier: NSUserInterfaceItemIdentifier("\(SortKey.name.rawValue)"))
        let visible = table.rows(in: scroll.contentView.bounds)
        guard column >= 0, visible.length > 0, visible.location != NSNotFound else { return }
        for row in visible.location..<NSMaxRange(visible) {
            guard let item = session.item(at: row),
                  let cell = table.view(atColumn: column, row: row, makeIfNecessary: false) as? MediaNameCell else { continue }
            cell.setLiveBadge(session.photoCatalog.isLiveComponent(item), for: item.url)
        }
    }

    /// Called when one thumbnail lands: repaint just that row.
    func refreshVisibleRow(_ index: Int) {
        guard let item = session.item(at: index) else { return }
        guard table.rows(in: scroll.contentView.bounds).contains(index) else { return }
        let column = table.column(withIdentifier: NSUserInterfaceItemIdentifier("\(SortKey.name.rawValue)"))
        guard column >= 0,
              let cell = table.view(atColumn: column, row: index, makeIfNecessary: false) as? MediaNameCell else { return }
        cell.configure(item: item, thumbnail: cachedRowThumbnail(for: item, index: index),
                       isLive: session.photoCatalog.isLiveComponent(item))
    }

    // MARK: - Data source

    private static func formatSize(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()
}

extension MediaListViewController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { session.items.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let item = session.item(at: row), let identifier = tableColumn?.identifier else { return nil }
        let key = SortKey(rawValue: Int(identifier.rawValue) ?? 0) ?? .name
        if key == .name {
            return nameCell(item: item, row: row, tableView: tableView)
        }
        let cell = textCell(tableView: tableView, identifier: identifier, rightAligned: key == .size)
        switch key {
        case .kind:
            let ext = item.url.pathExtension.uppercased()
            if item.isDirectory {
                cell.textField?.stringValue = L("文件夹")
            } else if ext.isEmpty {
                cell.textField?.stringValue = item.kind.localizedName
            } else {
                cell.textField?.stringValue = "\(ext) \(item.kind.localizedName)"
            }
        case .size:
            cell.textField?.stringValue = item.isDirectory ? "--" : Self.formatSize(item.size)
        case .dateModified:
            cell.textField?.stringValue = Self.dateFormatter.string(from: item.modified)
        case .dateCreated:
            cell.textField?.stringValue = Self.dateFormatter.string(from: item.created)
        default:
            cell.textField?.stringValue = ""
        }
        cell.setBaseColor(key == .size && !item.isDirectory ? .labelColor : .secondaryLabelColor)
        return cell
    }

    private func nameCell(item: MediaItem, row: Int, tableView: NSTableView) -> NSView {
        let identifier = NSUserInterfaceItemIdentifier("name")
        let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? MediaNameCell
            ?? MediaNameCell(identifier: identifier)
        cell.configure(item: item, thumbnail: cachedRowThumbnail(for: item, index: row),
                       isLive: session.photoCatalog.isLiveComponent(item))
        return cell
    }

    private func textCell(tableView: NSTableView, identifier: NSUserInterfaceItemIdentifier,
                          rightAligned: Bool) -> DetailTextCell {
        if let reused = tableView.makeView(withIdentifier: identifier, owner: self) as? DetailTextCell {
            reused.textField?.alignment = rightAligned ? .right : .left
            return reused
        }
        let cell = DetailTextCell()
        cell.identifier = identifier
        let field = NSTextField(labelWithString: "")
        field.translatesAutoresizingMaskIntoConstraints = false
        field.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        field.textColor = .secondaryLabelColor
        field.alignment = rightAligned ? .right : .left
        field.lineBreakMode = .byTruncatingTail
        cell.addSubview(field)
        cell.textField = field
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: rightAligned ? -14 : -6),
            field.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !suppressSelectionCallback, !table.isSelectingFromBlank else { return }
        session.setSelection(table.selectedRowIndexes)
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        session.item(at: row).map { MediaDrag.pasteboardItem(for: $0.url) }
    }

    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo,
                   proposedRow row: Int, proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        let item = dropOperation == .on ? session.item(at: row) : nil
        if item?.isDirectory != true { tableView.setDropRow(-1, dropOperation: .on) }
        return MediaDrag.plan(info, in: session.directory, over: item)?.operation ?? []
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo,
                   row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
        let item = dropOperation == .on ? session.item(at: row) : nil
        guard let browser, let drop = MediaDrag.plan(info, in: session.directory, over: item) else { return false }
        browser.transferFiles(drop.urls, to: drop.destination, move: drop.operation == .move)
        return true
    }

    override func rightMouseDown(with event: NSEvent) {
        let point = table.convert(event.locationInWindow, from: nil)
        let row = table.row(at: point)
        let clicked = session.item(at: row)
        if clicked != nil, !session.selection.contains(row) {
            session.select(index: row)
        }
        guard let menu = menuProvider?(clicked) else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: table)
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard !suppressSortCallback,
              let descriptor = tableView.sortDescriptors.first,
              let raw = descriptor.key,
              let key = SortKey(rawValue: Int(raw) ?? 0) else { return }
        session.setSort(key: key, ascending: descriptor.ascending)
    }
}

private final class DetailTextCell: NSTableCellView {
    private var baseColor: NSColor = Theme.secondaryText

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { applyColor() }
    }

    func setBaseColor(_ color: NSColor) {
        baseColor = color
        applyColor()
    }

    private func applyColor() {
        textField?.textColor = backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : baseColor
    }
}

/// 只给已确认配对的项目创建。角标不接收鼠标事件，保留原图的点击与拖放行为。
final class LiveComponentBadge: NSImageView {
    init(side: CGFloat) {
        super.init(frame: NSRect(x: 0, y: 0, width: side, height: side))
        image = NSImage(systemSymbolName: "livephoto", accessibilityDescription: L("实况照片"))?
            .withSymbolConfiguration(.init(pointSize: side * 0.62, weight: .medium))
        contentTintColor = .white
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.54).cgColor
        layer?.cornerRadius = side / 2
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// 访达式紧凑单行名称单元格：22×22 圆角缩略图 + 单行文件名（视频行尾附带精简时长标签，不再重复抄右侧已有的大小与日期列）。
private final class MediaNameCell: NSTableCellView {
    private let thumb = NSImageView()
    private var displayedThumbnail: CGImage?
    private let playBadge = NSImageView()
    private var liveBadge: LiveComponentBadge?
    private let durationLabel = NSTextField(labelWithString: "")
    private var representedURL: URL?
    private var symbolTint: NSColor?

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        thumb.translatesAutoresizingMaskIntoConstraints = false
        thumb.imageScaling = .scaleProportionallyUpOrDown
        thumb.wantsLayer = true
        thumb.layer?.cornerRadius = 3
        thumb.layer?.masksToBounds = true
        addSubview(thumb)

        playBadge.translatesAutoresizingMaskIntoConstraints = false
        playBadge.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: L("视频"))?
            .withSymbolConfiguration(.init(pointSize: 7, weight: .bold))
        playBadge.contentTintColor = .white
        playBadge.wantsLayer = true
        playBadge.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.65).cgColor
        playBadge.layer?.cornerRadius = 5
        playBadge.isHidden = true
        addSubview(playBadge)

        let name = textField ?? NSTextField(labelWithString: "")
        name.translatesAutoresizingMaskIntoConstraints = false
        name.font = .systemFont(ofSize: 12.5)
        name.lineBreakMode = .byTruncatingMiddle
        name.maximumNumberOfLines = 1
        name.cell?.usesSingleLineMode = true
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        if textField == nil { addSubview(name); textField = name }

        durationLabel.translatesAutoresizingMaskIntoConstraints = false
        durationLabel.font = .systemFont(ofSize: 10.5)
        durationLabel.textColor = .tertiaryLabelColor
        durationLabel.alignment = .right
        durationLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        durationLabel.setContentHuggingPriority(.required, for: .horizontal)
        addSubview(durationLabel)

        NSLayoutConstraint.activate([
            thumb.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            thumb.centerYAnchor.constraint(equalTo: centerYAnchor),
            thumb.widthAnchor.constraint(equalToConstant: 22),
            thumb.heightAnchor.constraint(equalToConstant: 22),
            playBadge.trailingAnchor.constraint(equalTo: thumb.trailingAnchor, constant: 2),
            playBadge.bottomAnchor.constraint(equalTo: thumb.bottomAnchor, constant: 2),
            playBadge.widthAnchor.constraint(equalToConstant: 10),
            playBadge.heightAnchor.constraint(equalToConstant: 10),
            name.leadingAnchor.constraint(equalTo: thumb.trailingAnchor, constant: 8),
            name.trailingAnchor.constraint(lessThanOrEqualTo: durationLabel.leadingAnchor, constant: -6),
            name.centerYAnchor.constraint(equalTo: centerYAnchor),
            durationLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            durationLabel.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { applyColors() }
    }

    func setLiveBadge(_ visible: Bool, for url: URL) {
        guard url == representedURL, visible != (liveBadge != nil) else { return }
        if visible {
            let badge = LiveComponentBadge(side: 12)
            liveBadge = badge
            badge.translatesAutoresizingMaskIntoConstraints = false
            addSubview(badge)
            NSLayoutConstraint.activate([
                badge.widthAnchor.constraint(equalToConstant: 12),
                badge.heightAnchor.constraint(equalToConstant: 12),
                badge.leadingAnchor.constraint(equalTo: thumb.leadingAnchor, constant: -2),
                badge.topAnchor.constraint(equalTo: thumb.topAnchor, constant: -2)
            ])
        } else {
            liveBadge?.removeFromSuperview()
            liveBadge = nil
        }
    }

    func transitionSource(for url: URL, in container: NSView, fallback: CGImage?) -> BrowserTransitionSource? {
        guard representedURL == url, let image = displayedThumbnail ?? fallback else { return nil }
        let frame = thumb.convert(BrowserTransitionSource.imageRect(for: image, in: thumb.bounds, fill: false),
                                  to: container)
        return BrowserTransitionSource(image: image, frame: frame, imageFrame: frame, cornerRadius: thumb.layer?.cornerRadius ?? 0)
    }

    func configure(item: MediaItem, thumbnail: CGImage?, isLive: Bool) {
        representedURL = item.url
        displayedThumbnail = thumbnail
        setLiveBadge(isLive, for: item.url)
        textField?.stringValue = item.name
        if let thumbnail {
            thumb.image = NSImage(cgImage: thumbnail, size: NSSize(width: thumbnail.width, height: thumbnail.height))
            symbolTint = nil
        } else if let icon = MediaIcon.documentIcon(for: item) {
            thumb.image = icon
            symbolTint = nil
        } else {
            thumb.image = NSImage(systemSymbolName: MediaIcon.symbolName(for: item), accessibilityDescription: nil)
            symbolTint = item.isDirectory ? Theme.accent : Theme.secondaryText
        }
        applyColors()
        let isPlayableVideo = item.kind == .video && item.isNativelyPlayableVideo
        playBadge.isHidden = !isPlayableVideo
        guard isPlayableVideo else {
            durationLabel.stringValue = ""
            return
        }
        let stamp = (size: item.size, modified: item.modifiedInterval)
        if let known = VideoPosterStore.shared.cachedInfo(for: item.url, stamp: stamp), known.hasDuration {
            durationLabel.stringValue = known.durationText
            return
        }
        durationLabel.stringValue = ""
        VideoPosterStore.shared.info(for: item.url, stamp: stamp) { [weak self] info in
            guard let self, self.representedURL == item.url else { return }
            self.durationLabel.stringValue = info?.hasDuration == true ? (info?.durationText ?? "") : ""
        }
    }

    private func applyColors() {
        let onAccent = backgroundStyle == .emphasized
        let selected = NSColor.alternateSelectedControlTextColor
        textField?.textColor = onAccent ? selected : .labelColor
        durationLabel.textColor = onAccent ? selected : .tertiaryLabelColor
        thumb.contentTintColor = symbolTint.map { onAccent ? selected : $0 }
    }
}
