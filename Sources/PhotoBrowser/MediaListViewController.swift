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
        let width = max(1, CGFloat(image.width) * scale)
        let height = max(1, CGFloat(image.height) * scale)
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

/// Route the usable blank area below the last file to the table. AppKit can
/// return the scroll view itself for a content inset outside the document.
private final class MediaListScrollView: NSScrollView {
    private let dragMargin: CGFloat = 22

    override func tile() {
        super.tile()
        // AppKit owns the toolbar, table header and scroller insets. A long
        // inset table otherwise leaves just 5 pt of usable space past its last
        // row. Keep a finger-sized starting area above any horizontal scroller.
        let clip = contentView
        let overlap = horizontalScroller.flatMap { scroller -> CGFloat? in
            guard hasHorizontalScroller, !scroller.isHidden else { return nil }
            return scroller.frame.intersection(clip.frame).height
        } ?? 0
        let bottom = overlap + dragMargin
        if abs(clip.contentInsets.bottom - bottom) > 0.5 {
            clip.contentInsets.bottom = bottom
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        guard let table = documentView as? FinderListTableView, !isHiddenOrHasHiddenAncestor,
              contentView.frame.contains(convert(point, from: superview)) else { return hit }
        let p = table.convert(point, from: superview)
        guard table.isBelowLastRow(p) else { return hit }
        let viewport = BrowserTransitionSource.viewport(of: self, in: table)
        guard p.y >= viewport.minY, p.y < viewport.maxY + dragMargin else { return hit }
        for scroller in [horizontalScroller, verticalScroller].compactMap({ $0 }) where !scroller.isHidden {
            if scroller.bounds.contains(scroller.convert(point, from: superview)) { return hit }
        }
        return table
    }
}

/// AppKit tracks clicks, double-clicks, vertical selection and horizontal
/// drags starting on a row. Only gestures originating below the rows are ours.
final class FinderListTableView: NSTableView, MediaDragOrigin {
    let dropReceiver = MediaDropReceiver()
    var draggedMedia: [MediaItem] = []

    override func draggingExited(_ sender: NSDraggingInfo?) {
        dropReceiver.reset()
        super.draggingExited(sender)
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        dropReceiver.reset()
        super.draggingEnded(sender)
    }

    private struct BlankDrag {
        let origin: NSPoint
        let original: IndexSet
        let flags: NSEvent.ModifierFlags
        var pointer: NSPoint
        var moved = false
    }

    private var blankDrag: BlankDrag?
    private var trackingRow = false
    private var forceClickGroup: IndexSet?
    private var firstClick: (row: Int, group: IndexSet)?
    private var doubleClickGroup: (row: Int, group: IndexSet)?

    func trackClick(row: Int, count: Int, modifiers: NSEvent.ModifierFlags) {
        defer {
            firstClick = nil
            if count == 1, row >= 0, modifiers.intersection([.command, .shift]).isEmpty,
               selectedRowIndexes.count > 1, selectedRowIndexes.contains(row) {
                firstClick = (row, selectedRowIndexes)
            }
        }
        doubleClickGroup = count == 2 && firstClick?.row == row &&
            modifiers.intersection([.command, .shift]).isEmpty ? firstClick : nil
    }

    func groupForDoubleClick(at row: Int) -> IndexSet? {
        defer { doubleClickGroup = nil }
        return doubleClickGroup?.row == row ? doubleClickGroup?.group : nil
    }
    private let edgeScroll = SelectionAutoscroll()
    private var cancelled = false
    var isSelectingFromBlank: Bool { blankDrag != nil }
    var onCommitSelection: ((IndexSet) -> Void)?

    func preserveGroupThroughMouseUp(_ group: IndexSet) {
        if trackingRow { forceClickGroup = group }
    }

    fileprivate func isBelowLastRow(_ point: NSPoint) -> Bool {
        numberOfRows == 0 || point.y >= rect(ofRow: numberOfRows - 1).maxY
    }

    override func mouseDown(with event: NSEvent) {
        cancelBlankSelection()
        cancelled = false
        let local = convert(event.locationInWindow, from: nil)
        trackClick(row: row(at: local), count: event.clickCount, modifiers: event.modifierFlags)
        if !isBelowLastRow(local) {
            trackingRow = true
            super.mouseDown(with: event)
            trackingRow = false
            // NSTableView can defer the normal single selection until the
            // end of its tracking loop. A force click has already previewed it.
            if let group = forceClickGroup {
                forceClickGroup = nil
                if group != selectedRowIndexes { selectRowIndexes(group, byExtendingSelection: false) }
            }
            return
        }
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
        edgeScroll.update(view: self, pointer: event.locationInWindow, maximumSpeed: rowHeight * 60)
    }

    override func mouseUp(with event: NSEvent) {
        guard !cancelled else { cancelled = false; return }
        guard blankDrag != nil else { return super.mouseUp(with: event) }
        edgeScroll.stop()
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
    fileprivate func previewSelection() {
        guard let drag = blankDrag, drag.moved, numberOfRows > 0 else { return }
        let viewport = enclosingScrollView.map { BrowserTransitionSource.viewport(of: $0, in: self) } ?? visibleRect
        let y = max(0, viewport.minY, min(convert(drag.pointer, from: nil).y, viewport.maxY))
        let end = rect(ofRow: numberOfRows - 1).maxY
        let range = rows(in: NSRect(x: bounds.midX, y: y, width: 1, height: max(0, end - y)))
        let next: IndexSet
        if range.length == 0 || range.location == NSNotFound {
            next = drag.original
        } else {
            let hits = IndexSet(integersIn: range.location..<numberOfRows)
            if drag.flags.contains(.command) { next = drag.original.symmetricDifference(hits) }
            else if drag.flags.contains(.shift) { next = drag.original.union(hits) }
            else { next = hits }
        }
        if selectedRowIndexes != next { selectRowIndexes(next, byExtendingSelection: false) }
    }

    @discardableResult
    func cancelBlankSelection() -> Bool {
        guard let drag = blankDrag else { return false }
        edgeScroll.stop()
        selectRowIndexes(drag.original.intersection(IndexSet(integersIn: 0..<numberOfRows)), byExtendingSelection: false)
        blankDrag = nil
        cancelled = true
        return true
    }

    func cancelRowPress() {
        forceClickGroup = nil
        firstClick = nil
        doubleClickGroup = nil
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
        let pipeline = ThumbnailPipeline(maxPixelSize: ThumbnailTier.small.pixels,
                                         memoryBudget: ThumbnailMemoryStore.preferredMemoryBudget.listBytes,
                                         diskCache: .shared)
        pipeline.configureMediaDecoding(volume: session.volume, tier: .small)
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
    private var loadedVolume: VolumeKind?
    private var renderedRevision = -1
    private var pendingFileChange: BrowserSession.FileChange?
    private var filterAnchor: BrowserSession.FilterAnchor?
    private var scrollOffsets = ScrollHistory()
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
            version: item.version,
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
        table.registerForDraggedTypes(MediaDrag.dropTypes)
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
        updateVisibleRows()
    }

    /// AppKit lays out rows underneath the translucent toolbar and header.
    /// Keep partly exposed rows, including those in the bottom drag margin.
    private var thumbnailRows: NSRange {
        let clip = scroll.contentView
        var rect = clip.convert(clip.bounds, to: table)
        let covered = min(rect.height, max(0, clip.contentInsets.top))
        rect.origin.y += covered
        rect.size.height -= covered
        return table.rows(in: rect)
    }

    private func updateVisibleRows() {
        let range = thumbnailRows
        if lastLayoutRevision != loadedRevision || lastLayoutVisibleRange != range {
            lastLayoutRevision = loadedRevision
            lastLayoutVisibleRange = range
            requestVisibleThumbnails()
        }
    }

    private var minimumOffset: CGFloat { -scroll.contentView.contentInsets.top }
    private var currentOffset: CGFloat { scroll.contentView.bounds.minY }

    @objc private func scrolled() {
        guard isActive, !suppressSelectionCallback else { return }
        // Two-finger scrolling can move the document without another mouseDragged.
        // Preview from the original group and the same window-space pointer that
        // mouseUp will use. Keep session/EXIF updates deferred until release.
        table.previewSelection()
        if let key = restoredDirectoryKey, !key.isEmpty, !session.items.isEmpty, !session.isLoading {
            if currentOffset > minimumOffset + 1 {
                scrollOffsets[key] = currentOffset
            } else {
                scrollOffsets[key] = nil
            }
        }
        thumbnails.notifyUserInteraction()
        updateVisibleRows()
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func windowLostFocus(_ note: Notification) {
        if (note.object as? NSWindow) === table.window { table.cancelBlankSelection() }
    }

    @objc private func doubleClicked() {
        let row = table.clickedRow
        guard row >= 0 else { return }
        openItem(at: row, restoring: table.groupForDoubleClick(at: row))
    }

    func openItem(at row: Int, restoring group: IndexSet? = nil) {
        guard let item = session.item(at: row) else { return }
        browser?.activateItem(item, restoring: group)
    }

    // MARK: - Thumbnail scheduling

    func setLoadingAllowed(_ allowed: Bool) {
        if !allowed {
            table.cancelRowPress()
            pendingFileChange = nil
            table.cancelBlankSelection()
        }
        let becameVisible = allowed && !isActive
        isActive = allowed
        if becameVisible {
            refreshLiveBadges()
            let rows = thumbnailRows
            if rows.location != NSNotFound {
                for index in rows.location..<NSMaxRange(rows) where session.item(at: index)?.kind == .video {
                    refreshVisibleRow(index)
                }
            }
        }
        // Install the current viewport before waking reads left over from a
        // previous visit to the list.
        if allowed { requestVisibleThumbnails() }
        thumbnails.setPaused(!allowed)
    }

    func requestVisibleThumbnails() {
        guard isActive else { return }
        let range = thumbnailRows
        guard range.length > 0, range.location != NSNotFound else {
            thumbnails.request(indices: [])
            return
        }
        let visible = range.location..<(range.location + range.length)
        let first = max(0, range.location - 12)
        let last = min(session.items.count - 1, range.location + range.length + 24)
        guard last >= first else { return }
        let nameColumn = table.column(withIdentifier: NSUserInterfaceItemIdentifier("\(SortKey.name.rawValue)"))
        let needed = visibleFirstOrder(visible: Array(visible), lower: first, upper: last).filter { index in
            guard let item = session.item(at: index), !item.isDirectory, item.kind.hasPoster else { return false }
            guard let image = cachedRowThumbnail(for: item, index: index) else { return true }
            // Native row insertions retain the surrounding views. A preview can have
            // reached shared memory since those views were created, without an onReady
            // for this list. Fill only matching visible placeholders, with no new read.
            if renderedRevision == session.listingRevision, visible.contains(index), nameColumn >= 0,
               index < table.numberOfRows,
               let cell = table.view(atColumn: nameColumn, row: index, makeIfNecessary: false) as? MediaNameCell {
                cell.fillPlaceholder(for: item, image: image)
            }
            return false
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
        let maxOffset = max(minimumOffset, table.frame.height - scroll.contentView.bounds.height + scroll.contentView.contentInsets.bottom)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: min(max(minimumOffset, y), maxOffset)))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    private func rememberScrollOffset() {
        guard let key = scrollOffsetKey, !key.isEmpty else { return }
        if currentOffset > minimumOffset + 1 {
            scrollOffsets[key] = currentOffset
        } else {
            scrollOffsets[key] = nil
        }
    }

    private func restoreScrollOffsetIfNeeded() {
        let key = session.directory?.browsingPath ?? ""
        if key != restoredDirectoryKey {
            scrollOffsetKey = key
        }
        guard !session.items.isEmpty, isViewLoaded else { return }
        guard restoredDirectoryKey != key else { return }
        restoredDirectoryKey = key
        table.layoutSubtreeIfNeeded()
        if let saved = scrollOffsets[key], saved > minimumOffset + 1 {
            let maxOffset = max(minimumOffset, table.frame.height - scroll.contentView.bounds.height + scroll.contentView.contentInsets.bottom)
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

    func captureFilterAnchor() {
        guard isViewLoaded, renderedRevision == session.listingRevision, !session.items.isEmpty else { return }
        let viewport = BrowserTransitionSource.viewport(of: scroll, in: table)
        let rows = table.rows(in: viewport)
        guard rows.length > 0 else { return }
        let range = rows.location..<NSMaxRange(rows)
        let selected = table.selectedRow
        let index = range.contains(selected) && session.selection.contains(selected) ? selected
            : (range.first(where: session.selection.contains) ?? rows.location)
        guard session.items.indices.contains(index) else { return }
        filterAnchor = .init(items: session.items, index: index, top: table.rect(ofRow: index).minY - viewport.minY)
    }

    var browsingAnchor: Int? {
        guard isViewLoaded, renderedRevision == session.listingRevision else { return nil }
        let rows = thumbnailRows
        guard rows.location != NSNotFound, rows.length > 0 else { return nil }
        let visible = rows.location..<NSMaxRange(rows)
        return visible.first(where: session.selection.contains) ?? visible.first
    }

    func synchronizeBackgroundListing() {
        guard isViewLoaded, view.superview != nil, !isActive,
              renderedRevision != session.listingRevision || loadedVolume != session.volume else { return }
        reload()
    }

    func updateFiles() {
        let currentKey = session.directory?.browsingPath ?? ""
        let changingDirectory = scrollOffsetKey != nil && scrollOffsetKey != currentKey
        if changingDirectory || loadedRevision != session.listingRevision {
            table.cancelRowPress()
            table.cancelBlankSelection()
        }
        if changingDirectory {
            rememberScrollOffset()
            restoredDirectoryKey = nil
            filterAnchor = nil
            pendingFileChange = nil
        }
        guard loadedRevision != session.listingRevision || loadedVolume != session.volume else { return }
        loadedRevision = session.listingRevision
        loadedVolume = session.volume
        thumbnails.configureMediaDecoding(volume: session.volume, tier: .small)
        thumbnails.reset(items: session.items)
    }

    func prepareFileChange(_ change: BrowserSession.FileChange) {
        guard isActive, renderedRevision == session.listingRevision, !table.isSelectingFromBlank,
              table.numberOfRows == change.oldCount else { return }
        pendingFileChange = change
    }

    /// Apply the whole verified batch together, even if additions and removals cancel out in count.
    private func animateFileChange() -> Bool {
        guard let change = pendingFileChange, change.canAnimate, change.oldCount == table.numberOfRows,
              change.newCount == session.items.count, filterAnchor == nil, session.loadError == nil,
              table.window?.isVisible == true, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        else { return false }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.22
            // Growing the table without implicit animation can immediately finish
            // AppKit's insertion. Scope this to row updates, never the clip view.
            context.allowsImplicitAnimation = true
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.74, 0.28, 1)
            table.beginUpdates()
            if !change.removed.isEmpty { table.removeRows(at: change.removed, withAnimation: .effectFade) }
            if !change.inserted.isEmpty { table.insertRows(at: change.inserted, withAnimation: .effectFade) }
            table.endUpdates()
        }
        if !change.updated.isEmpty {
            table.reloadData(forRowIndexes: change.updated, columnIndexes: IndexSet(integersIn: 0..<table.numberOfColumns))
        }
        return true
    }

    /// Keep already realised rows for large batches. Adjust only the contiguous
    /// tail, then rebind every available cell by its final index (including any
    /// AppKit has prepared just outside the viewport). Never animate the tail.
    private func rebindRows() -> Bool {
        let old = table.numberOfRows, new = session.items.count
        guard let change = pendingFileChange, !change.canAnimate, change.oldCount == old,
              change.newCount == new, abs(new - old) <= 4096, old > 0, new > 0 else { return false }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            if old != new {
                table.beginUpdates()
                if old > new { table.removeRows(at: IndexSet(integersIn: new..<old), withAnimation: []) }
                else { table.insertRows(at: IndexSet(integersIn: old..<new), withAnimation: []) }
                table.endUpdates()
            }
            let columns = table.tableColumns.map { SortKey(rawValue: Int($0.identifier.rawValue) ?? 0) ?? .name }
            table.enumerateAvailableRowViews { rowView, index in
                guard let item = self.session.item(at: index) else { return }
                for (column, key) in columns.enumerated() {
                    let view = rowView.view(atColumn: column)
                    if let name = view as? MediaNameCell {
                        name.configure(item: item, thumbnail: self.cachedRowThumbnail(for: item, index: index),
                                       isLive: self.session.photoCatalog.isLiveComponent(item))
                        name.updateTransitionVisibility(self.detailTransitionURL)
                    } else if let cell = view as? DetailTextCell {
                        self.configure(cell, item: item, key: key)
                    }
                }
            }
        }
        return true
    }

    func reload() {
        updateFiles()
        syncSortIndicator()
        let listingChanged = renderedRevision != session.listingRevision
        if pendingFileChange == nil, filterAnchor == nil,
           let changes = session.replacements(since: renderedRevision),
           changes.count <= BrowserSession.FileChange.animationLimit,
           table.numberOfRows == session.items.count {
            renderedRevision = session.listingRevision
            suppressSelectionCallback = true
            table.reloadData(forRowIndexes: changes, columnIndexes: IndexSet(integersIn: 0..<table.numberOfColumns))
            suppressSelectionCallback = false
            refreshLiveBadges()
        } else if listingChanged {
            renderedRevision = session.listingRevision
            // 访达排序原则：重排列表绝不拽走当前滚动视口（停在顶部点大小正/反序永远稳稳停在顶部）。
            var preservedOrigin = scroll.contentView.bounds.origin
            // An initially empty folder has not needed a scroll restoration yet.
            let isSameDirectory = restoredDirectoryKey == (session.directory?.browsingPath ?? "")
                || pendingFileChange?.oldCount == 0
            suppressSelectionCallback = true
            let animated = isSameDirectory && animateFileChange()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            let index = filterAnchor.flatMap { session.filterTarget(for: $0) }
            if let index, let anchor = filterAnchor, index < table.numberOfRows {
                preservedOrigin.y = table.rect(ofRow: index).minY - anchor.top - scroll.contentView.contentInsets.top
                if preservedOrigin.y < currentOffset { scroll.contentView.scroll(to: preservedOrigin) }
            }
            if animated || (isSameDirectory && filterAnchor == nil && rebindRows()) {
                // NSScrollView constrains its document using the last measured intrinsic
                // height. Row updates alone can leave the last inserted rows unreachable.
                table.invalidateIntrinsicContentSize()
                scroll.layoutSubtreeIfNeeded()
                preservedOrigin = scroll.contentView.constrainBoundsRect(
                    NSRect(origin: preservedOrigin, size: scroll.contentView.bounds.size)).origin
            } else {
                table.reloadData()
                if isSameDirectory, let batch = pendingFileChange, !batch.canAnimate {
                    scroll.layoutSubtreeIfNeeded()
                    preservedOrigin = scroll.contentView.constrainBoundsRect(
                        NSRect(origin: preservedOrigin, size: scroll.contentView.bounds.size)).origin
                }
            }
            if isSameDirectory {
                if let anchor = filterAnchor, let index {
                    filterAnchor = nil
                    // NSTableView 由外层滚动视图约束文档高度。仅布局表格会在清除筛选时沿用旧上限。
                    scroll.layoutSubtreeIfNeeded()
                    let clip = scroll.contentView
                    let target = table.rect(ofRow: index).minY - anchor.top - clip.contentInsets.top
                    let limit = max(minimumOffset, table.frame.height - clip.bounds.height + clip.contentInsets.bottom)
                    preservedOrigin.y = min(limit, max(minimumOffset, target))
                }
                if scroll.contentView.bounds.origin != preservedOrigin {
                    scroll.contentView.scroll(to: preservedOrigin)
                    scroll.reflectScrolledClipView(scroll.contentView)
                }
                rememberScrollOffset()
            }
            suppressSelectionCallback = false
        }
        if listingChanged || !session.isLoading { pendingFileChange = nil }
        if !table.isSelectingFromBlank && table.selectedRowIndexes != session.selection {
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

    private var detailTransitionURL: URL?
    func setDetailTransitionURL(_ url: URL?) {
        detailTransitionURL = url
        let column = table.column(withIdentifier: NSUserInterfaceItemIdentifier("\(SortKey.name.rawValue)"))
        let visible = table.rows(in: scroll.contentView.bounds)
        guard column >= 0, visible.length > 0, visible.location != NSNotFound else { return }
        for row in visible.location..<NSMaxRange(visible) {
            let cell = table.view(atColumn: column, row: row, makeIfNecessary: false) as? MediaNameCell
            cell?.updateTransitionVisibility(url)
        }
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
                       isLive: session.photoCatalog.isLiveComponent(item), loadDuration: isActive)
        cell.updateTransitionVisibility(detailTransitionURL)
    }

    // MARK: - Data source

    private static let sizeFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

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
        configure(cell, item: item, key: key)
        return cell
    }

    private func configure(_ cell: DetailTextCell, item: MediaItem, key: SortKey) {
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
            cell.textField?.stringValue = item.isDirectory ? "--" : Self.sizeFormatter.string(fromByteCount: item.size)
        case .dateModified:
            cell.textField?.stringValue = Self.dateFormatter.string(from: item.modified)
        case .dateCreated:
            cell.textField?.stringValue = Self.dateFormatter.string(from: item.created)
        default:
            cell.textField?.stringValue = ""
        }
        cell.setBaseColor(key == .size && !item.isDirectory ? .labelColor : .secondaryLabelColor)
    }

    private func nameCell(item: MediaItem, row: Int, tableView: NSTableView) -> NSView {
        let identifier = NSUserInterfaceItemIdentifier("name")
        let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? MediaNameCell
            ?? MediaNameCell(identifier: identifier)
        cell.configure(item: item, thumbnail: cachedRowThumbnail(for: item, index: row),
                       isLive: session.photoCatalog.isLiveComponent(item), loadDuration: isActive)
        cell.updateTransitionVisibility(detailTransitionURL)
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
        guard isActive, !suppressSelectionCallback, !table.isSelectingFromBlank else { return }
        session.setSelection(table.selectedRowIndexes)
    }

    func tableView(_ tableView: NSTableView, didRemove rowView: NSTableRowView, forRow row: Int) {
        for case let cell as MediaNameCell in rowView.subviews { cell.cancelDurationRequest() }
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard let item = session.item(at: row) else { return nil }
        let folderSelected = item.url.isSSHLibrary &&
            tableView.selectedRowIndexes.first.flatMap(session.item(at:))?.isDirectory == true
        return MediaDrag.writer(item, internalOnly: folderSelected, browser: browser)
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession,
                   willBeginAt screenPoint: NSPoint, forRowIndexes rowIndexes: IndexSet) {
        table.draggedMedia = rowIndexes.compactMap { self.session.item(at: $0) }
        let containsRemoteFolder = table.draggedMedia.contains { $0.url.isSSHLibrary && $0.isDirectory }
        table.setDraggingSourceOperationMask(containsRemoteFolder ? [] : .copy, forLocal: false)
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession,
                   endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        table.draggedMedia.removeAll()
    }

    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo,
                   proposedRow row: Int, proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        let item = dropOperation == .on ? session.item(at: row) : nil
        if item?.isDirectory != true { tableView.setDropRow(-1, dropOperation: .on) }
        return table.dropReceiver.validate(info, browser: browser, over: item)
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo,
                   row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
        let item = dropOperation == .on ? session.item(at: row) : nil
        return table.dropReceiver.accept(info, browser: browser, over: item)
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
    static func glyph(side: CGFloat) -> NSImage? {
        NSImage(systemSymbolName: "livephoto", accessibilityDescription: L("实况照片"))?
            .withSymbolConfiguration(.init(pointSize: side * 0.62, weight: .medium))
    }

    static func placement(in frame: CGRect, side: CGFloat) -> CGRect? {
        let inset: CGFloat = min(frame.width, frame.height) < 78 ? 4 : 8
        guard min(frame.width, frame.height) >= side + 2 * inset else { return nil }
        return CGRect(x: frame.minX + inset, y: frame.maxY - side - inset, width: side, height: side)
    }

    init(side: CGFloat) {
        super.init(frame: NSRect(x: 0, y: 0, width: side, height: side))
        image = Self.glyph(side: side)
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
    private var durationToken: VideoPosterStore.InfoToken?
    private var representedURL: URL?
    private var representedVersion: MediaVersion?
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
            badge.alphaValue = thumb.alphaValue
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

    func cancelDurationRequest() { durationToken = nil }

    func updateTransitionVisibility(_ url: URL?) {
        let alpha: CGFloat = url != nil && representedURL == url ? 0 : 1
        guard thumb.alphaValue != alpha else { return }
        thumb.alphaValue = alpha
        playBadge.alphaValue = alpha
        liveBadge?.alphaValue = alpha
    }

    func fillPlaceholder(for item: MediaItem, image: CGImage) {
        guard displayedThumbnail == nil, representedURL == item.url, representedVersion == item.version else { return }
        display(image)
        applyColors()
    }

    private func display(_ image: CGImage) {
        displayedThumbnail = image
        thumb.image = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        symbolTint = nil
    }

    func configure(item: MediaItem, thumbnail: CGImage?, isLive: Bool, loadDuration: Bool = true) {
        cancelDurationRequest()
        representedURL = item.url
        representedVersion = item.version
        displayedThumbnail = nil
        setLiveBadge(isLive, for: item.url)
        textField?.stringValue = item.name
        if let thumbnail {
            display(thumbnail)
        } else if let icon = MediaIcon.documentIcon(for: item) {
            if thumb.image !== icon { thumb.image = icon }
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
        let stamp = item.version
        if let known = VideoPosterStore.shared.cachedInfo(for: item.url, stamp: stamp), known.hasDuration {
            durationLabel.stringValue = known.durationText
            return
        }
        durationLabel.stringValue = ""
        guard loadDuration else { return }
        let token = VideoPosterStore.InfoToken()
        durationToken = token
        VideoPosterStore.shared.info(for: item.url, stamp: stamp, token: token) { [weak self] info in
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
