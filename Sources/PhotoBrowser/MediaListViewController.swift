import AppKit
import PhotoBrowserCore

/// Index-based thumbnail sequence for the filmstrip, so it can pull an already-decoded
/// preview from whichever view is currently showing the photos.
protocol MediaThumbnailSequence: AnyObject {
    var mediaItemCount: Int { get }
    func thumbnail(at index: Int) -> CGImage?
    func mediaItem(at index: Int) -> MediaItem?
}

/// 访达式列表表格：
/// 1. `verticalMotionCanBeginDrag = false` 让鼠标按住上下滑动直接连续多选行（而不是把单文件拖走），
///    水平拖动已选中行时照常把文件拖出到其他目录或外部应用；
/// 2. 点击末尾空白区域自动取消选择。
final class FinderListTableView: NSTableView {
    var onEmptyClick: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        if row(at: local) < 0 {
            onEmptyClick?()
            return
        }
        super.mouseDown(with: event)
    }
}

final class MediaListViewController: NSViewController, MediaThumbnailSequence {
    private let session: BrowserSession
    let table = FinderListTableView()
    private let scroll = NSScrollView()
    /// 按「路径 + 大小 + 修改时间」缓存列表小缩略图，点击任何表头排序时 0ms 原地复用、绝不闪烁重解。
    private let urlThumbCache: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.countLimit = 4096
        return cache
    }()

    private(set) lazy var thumbnails: ThumbnailPipeline = {
        let pipeline = ThumbnailPipeline(
            maxPixelSize: ThumbnailTier.small.pixels,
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
        pipeline.cancellableBoundedDecode = { [weak self] url, edge, knownSize, shouldContinue in
            if MediaKind(extension: url.pathExtension) == .video {
                let poster = try VideoPosterStore.shared.poster(for: url, maxPixelSize: edge)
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
    private var visibleIndices = Set<Int>()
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

    var mediaItemCount: Int { session.items.count }
    func mediaItem(at index: Int) -> MediaItem? { session.item(at: index) }
    func thumbnail(at index: Int) -> CGImage? {
        guard let item = session.item(at: index) else { return nil }
        return cachedRowThumbnail(for: item, index: index)
    }

    private func cacheKey(for item: MediaItem) -> NSString {
        "\(item.url.standardizedFileURL.path)|\(item.size)|\(item.modifiedInterval.bitPattern)" as NSString
    }

    private func cachedRowThumbnail(for item: MediaItem, index: Int) -> CGImage? {
        let key = cacheKey(for: item)
        if let hit = urlThumbCache.object(forKey: key) { return hit }
        if let shared = ThumbnailMemoryStore.shared.preview(
            url: item.url,
            version: (item.size, item.modifiedInterval),
            edge: max(48, drawnPixels)
        )?.image {
            urlThumbCache.setObject(shared, forKey: key)
            return shared
        }
        if let local = thumbnails.preview(at: index)?.image {
            urlThumbCache.setObject(local, forKey: key)
            return local
        }
        return nil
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
        table.onEmptyClick = { [weak self] in self?.session.clearSelection() }
        table.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
        table.setDraggingSourceOperationMask([.copy], forLocal: false)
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

    @objc private func doubleClicked() {
        let row = table.clickedRow
        guard row >= 0 else { return }
        openItem(at: row)
    }

    func openItem(at row: Int) {
        guard session.item(at: row) != nil else { return }
        // 双击和访达一致：文件交给系统默认应用，文件夹在应用里进去。
        session.select(index: row)
        browser?.openItem()
    }

    // MARK: - Thumbnail scheduling

    func setLoadingAllowed(_ allowed: Bool) {
        thumbnails.setPaused(!allowed)
        if allowed { requestVisibleThumbnails() }
    }

    func requestVisibleThumbnails() {
        let range = table.rows(in: scroll.contentView.bounds)
        guard range.length > 0 else { return }
        let visible = range.location..<(range.location + range.length)
        let first = max(0, range.location - 12)
        let last = min(session.items.count - 1, range.location + range.length + 24)
        guard last >= first else { return }
        visibleIndices = Set(first...last)
        let needed = visibleFirstOrder(visible: Array(visible), lower: first, upper: last).filter { index in
            guard let item = session.item(at: index), !item.isDirectory, item.kind.hasPoster else { return false }
            return urlThumbCache.object(forKey: cacheKey(for: item)) == nil
        }
        thumbnails.request(indices: needed)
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
        suppressSelectionCallback = true
        table.selectRowIndexes(session.selection, byExtendingSelection: false)
        suppressSelectionCallback = false
        restoreScrollOffsetIfNeeded()
        requestVisibleThumbnails()
    }

    func scrollToSelection() {
        guard let index = session.selection.first, index < session.items.count else { return }
        let visible = table.rows(in: scroll.contentView.bounds)
        if !visible.contains(index) {
            table.scrollRowToVisible(index)
        }
    }

    /// Called when one thumbnail lands: repaint just that row.
    func refreshVisibleRow(_ index: Int) {
        guard let item = session.item(at: index) else { return }
        if let image = thumbnails.preview(at: index)?.image {
            urlThumbCache.setObject(image, forKey: cacheKey(for: item))
        }
        guard table.rows(in: scroll.contentView.bounds).contains(index) else { return }
        let column = table.column(withIdentifier: NSUserInterfaceItemIdentifier("\(SortKey.name.rawValue)"))
        guard column >= 0,
              let cell = table.view(atColumn: column, row: index, makeIfNecessary: false) as? MediaNameCell else { return }
        cell.configure(item: item, thumbnail: cachedRowThumbnail(for: item, index: index))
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
                cell.textField?.stringValue = "文件夹"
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

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        StableViewRowView()
    }

    private func nameCell(item: MediaItem, row: Int, tableView: NSTableView) -> NSView {
        let identifier = NSUserInterfaceItemIdentifier("name")
        let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? MediaNameCell
            ?? MediaNameCell(identifier: identifier)
        cell.configure(item: item, thumbnail: cachedRowThumbnail(for: item, index: row))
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
        guard !suppressSelectionCallback else { return }
        session.setSelection(table.selectedRowIndexes)
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        session.item(at: row).map { MediaDrag.pasteboardItem(for: $0.url) }
    }

    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo,
                   proposedRow row: Int, proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        guard session.directory != nil, !MediaDrag.read(info.draggingPasteboard).isEmpty else { return [] }
        return MediaDrag.operation(for: info)
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo,
                   row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
        let urls = MediaDrag.read(info.draggingPasteboard)
        guard !urls.isEmpty, let directory = session.directory, let browser else { return false }
        browser.transferFiles(urls, to: directory, move: info.draggingSourceOperationMask.contains(.move))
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
        textField?.textColor = backgroundStyle == .emphasized ? .white : baseColor
    }
}

/// 访达式紧凑单行名称单元格：22×22 圆角缩略图 + 单行文件名（视频行尾附带精简时长标签，不再重复抄右侧已有的大小与日期列）。
private final class MediaNameCell: NSTableCellView {
    private let thumb = NSImageView()
    private let playBadge = NSImageView()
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
        playBadge.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: "视频")?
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

    func configure(item: MediaItem, thumbnail: CGImage?) {
        representedURL = item.url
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
        textField?.textColor = onAccent ? .white : .labelColor
        durationLabel.textColor = onAccent ? NSColor.white.withAlphaComponent(0.85) : .tertiaryLabelColor
        thumb.contentTintColor = symbolTint.map { onAccent ? .white : $0 }
    }
}

extension Notification.Name {
    static let openInSingleView = Notification.Name("PhotoBrowser.openInSingleView")
    static let revealSelection = Notification.Name("PhotoBrowser.revealSelection")
}
