import AppKit
import PhotoBrowserCore

/// Thumbnail wall. `NSCollectionView` recycles cells, so a directory with tens of thousands
/// of photos still only keeps the visible ones alive; thumbnails are requested for the
/// visible rectangle plus a small margin and cancelled implicitly when the view scrolls on.
final class MediaGridViewController: NSViewController {
    private let session: BrowserSession
    let collection = NavigableCollectionView()
    private let scroll = NSScrollView()
    let pinch = GridPinchFeedback()
    /// 墙的四档列数共用高清缩略图，解码策略随清单所属卷更新。
    private(set) lazy var thumbnails: ThumbnailPipeline = {
        let pipeline = ThumbnailPipeline(maxPixelSize: ThumbnailTier.large.pixels, diskCache: .shared,
                                         upgradesThumbnails: true)
        pipeline.maxConcurrentJobs = 3
        pipeline.configureMediaDecoding(volume: session.volume, tier: .large)
        return pipeline
    }()

    private(set) var isTransitioning = false
    private var margin = 4
    private var pressure: MemoryPressureLevel = .normal

    func setMemoryPressure(_ level: MemoryPressureLevel) {
        guard pressure != level else { return }
        pressure = level
        localPrefetchTier = nil
        if level != .normal { pinch.clear(); fileTransition.finish() }
        thumbnails.setMemoryPressure(level)
        folderPreviews.setMemoryPressure(level)
        guard isActive else { return }
        if level.allowsPrefetch {
            requestVisibleThumbnails()
        } else {
            // The thumbnail pipeline already dropped its margin. Reissuing the
            // entire viewport after cache eviction would reread cells on screen.
            let folders = visibleIndexes.compactMap { session.item(at: $0) }.filter(\.isDirectory)
            folderPreviews.setVisibleFolders(Set(folders.map(\.url)))
        }
    }
    fileprivate private(set) var isActive = false
    static let showsFilenamesKey = "GridShowsFilenames"
    /// Core Animation 强制把所有 `CATransition` 归入标准键 `kCATransition`（`"transition"`），查询与取消也必须使用该键。
    static let zoomTransitionKey = kCATransition
    /// 档位、排列方式与是否显示文件名：格子尺寸、缝、能不能裁切、底部标题带都由它们决定。
    private(set) var zoom: GridZoom = .five
    private(set) var style: GridStyle = .fit
    private(set) var showsFilenames: Bool = BrowserStorage.defaults.object(forKey: showsFilenamesKey) as? Bool ?? true
    var effectiveCaptionHeight: CGFloat { showsFilenames ? zoom.captionHeight : 0 }
    /// 上一次应用过的几何（列数 + 缝 + 照片区边长 + 标题高）：只有它变了才需要重排。
    private var appliedGeometry: (columns: Int, gap: CGFloat, area: CGFloat, caption: CGFloat) = (0, 0, 0, -1)
    private var lastLayoutDemand: (revision: Int, visible: [Int], folderTier: Int) = (-1, [], 0)
    private(set) var fullReloadCountForTesting = 0
    /// 文件夹格子的拼贴。
    private let folderPreviews = FolderPreviewProvider()
    private var changedSubfolders = Set<URL>()
    private var localPrefetchTier: Int?
    /// Set by the shell: builds the right-click menu for the item under the pointer.
    var menuProvider: ((MediaItem?) -> NSMenu?)?
    weak var browser: BrowserController?
    /// Set while the controller itself restores the collection view's selection, so the
    /// resulting notification is not treated as a user selection.
    private var suppressSelectionCallback = false
    private var marqueeBaseSelection: IndexSet?
    private var marqueePreview: IndexSet?
    private var marqueeFrames: [Int: CGRect] = [:]
    // 第一次松手立即提交单选。只有系统识别出的同格双击才能取回原选区。
    private var groupBeforeClick: (index: Int, selection: IndexSet)?
    var fileTransition: GridFileTransition { collection.fileTransition }
    private var pendingFileChange: GridFileTransition.Change?
    // A visible cell may still have pixels after NSCache evicted its entry.
    // Borrow them only for this reload, with the original file version attached.
    private var picturesForFileChange: [URL: (item: MediaItem, image: CGImage)] = [:]

    func prepareFileChange(_ change: BrowserSession.FileChange) {
        guard isActive, renderedRevision == session.listingRevision, !isTransitioning,
              !collection.isTrackingGesture, pinch.gesture == nil, !pinch.isSettling,
              collection.numberOfItems(inSection: 0) == change.oldCount else { return }
        pendingFileChange = change
        for case let cell as MediaGridItem in collection.visibleItems() {
            guard let row = collection.indexPath(for: cell)?.item, !change.removed.contains(row),
                  let item = session.item(at: row), let image = cell.displayedContent(for: item)?.image else { continue }
            picturesForFileChange[item.url] = (item, image)
        }
    }

    init(session: BrowserSession) {
        self.session = session
        super.init(nibName: nil, bundle: nil)
        folderPreviews.onNetworkReadFailure = { [weak session] url, error in
            session?.networkReadFailed(url, error: error)
        }
        folderPreviews.onUpgrade = { [weak self] folder, tier, preview in
            self?.deliverUpgradedFolderPreview(folder: folder, tier: tier, preview: preview)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var mediaItemCount: Int { session.items.count }

    /// 比例只改变格子内部的裁切；不失效布局、不改变行高，也不写滚动位置。
    @discardableResult
    func setStyle(_ value: GridStyle) -> Bool {
        pinch.clear()
        guard value != style else {
            browser?.syncGridStyleSelection()
            return false
        }
        fileTransition.finish()
        style = value
        if isViewLoaded {
            collection.cancelMarquee()
            let animate = view.window != nil && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            let area = (collection.collectionViewLayout as? GridLayout)?.photoArea ?? 0
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for case let cell as MediaGridItem in collection.visibleItems() {
                if animate { cell.beginTransition() } else { cell.cancelTransition() }
                cell.applyMetrics(zoom, style: style, photoArea: area, showsFilenames: showsFilenames)
            }
            CATransaction.commit()
        }
        browser?.syncGridStyleSelection()
        return true
    }

    /// 逐档放大或缩小。
    @discardableResult
    func stepZoom(_ delta: Int) -> GridZoom {
        let raw = min(GridZoom.allCases.count - 1, max(0, zoom.rawValue + delta))
        setZoom(GridZoom(rawValue: raw) ?? zoom)
        return zoom
    }

    @discardableResult
    func setZoom(_ value: GridZoom) -> Bool {
        pinch.clear()
        guard value != zoom else {
            browser?.syncZoomSelection()
            return false
        }
        zoom = value
        applyGeometry(animated: true)
        browser?.syncZoomSelection()
        return true
    }

    @discardableResult
    func setShowsFilenames(_ value: Bool, persist: Bool = false) -> Bool {
        pinch.clear()
        if persist {
            BrowserStorage.defaults.set(value, forKey: Self.showsFilenamesKey)
        }
        guard value != showsFilenames else { return false }
        showsFilenames = value
        applyGeometry(animated: false)
        return true
    }
    /// 分栏推拉或交互改宽前短暂延后后台缩略图与拼贴投递，避免在 160Hz 动画帧间抢占主线程。
    func pauseBackgroundWorkForInteractiveResize() {
        thumbnails.notifyUserInteraction()
        folderPreviews.notifyUserInteraction()
    }

    /// 切换目录瞬间立即中止在途子目录拼贴采样与后台读取，把全部 SMB 通道让给新目录枚举。
    func cancelPendingWorkForNavigation() {
        pinch.clear()
        pendingFileChange = nil
        changedSubfolders.removeAll()
        fileTransition.finish()
        folderPreviews.reset()
        thumbnails.notifyUserInteraction()
    }

    /// Test hook: 当前视口是否正在执行档位切换的原地交叉淡入淡出过渡。
    var hasActiveZoomTransitionForTesting: Bool {
        view.layer?.animation(forKey: Self.zoomTransitionKey) != nil
    }

    /// Test hook: scrolls the grid to a document offset without touching the selection.
    func scrollToOffsetForTesting(_ y: CGFloat) {
        let clip = scroll.contentView
        let limit = max(0, collection.frame.height - clip.bounds.height)
        clip.scroll(to: NSPoint(x: 0, y: min(max(0, y), limit)))
        scroll.reflectScrolledClipView(clip)
    }

    /// The cells actually inside the viewport, from the layout geometry.
    ///
    /// Deliberately not `indexPathsForVisibleItems()`: that reports AppKit's cell bookkeeping, which
    /// lags a programmatic scroll and is empty until the next layout pass — so a jump into the
    /// middle of a folder made the request fall back to "nothing is laid out, ask for the head",
    /// and the pictures behind the viewport were decoded first. Same reasoning as the wall's
    /// `visibleIndicesForTesting`.
    var visibleIndexes: [Int] {
        let rect = collection.visibleRect.intersection(BrowserTransitionSource.viewport(of: scroll, in: collection))
        guard !rect.isEmpty, let layout = collection.collectionViewLayout else { return [] }
        return layout.layoutAttributesForElements(in: rect)
            .filter { $0.representedElementCategory == .item && $0.frame.intersects(rect) }
            .compactMap { $0.indexPath?.item }
            .sorted()
    }

    /// Test hook: the item indexes the collection view is currently showing.
    var visibleIndexesForTesting: [Int] { visibleIndexes }
    /// Test hook: 某一格时长胶囊在集合视图坐标里的位置；没有时长时是 nil。
    func durationBadgeFrameForTesting(at index: Int) -> CGRect? {
        let path = IndexPath(item: index, section: 0)
        guard let cell = collection.item(at: path) as? MediaGridItem,
              let frame = cell.durationBadgeFrameForTesting else { return nil }
        return cell.view.convert(frame, to: collection)
    }

    /// Test hook: 某一格显示的时长文字。
    func durationTextForTesting(at index: Int) -> String? {
        (collection.item(at: IndexPath(item: index, section: 0)) as? MediaGridItem)?.durationTextForTesting
    }

    /// Test hook: 真正建了格子的条目下标（和上面按布局算出来的可见范围对照，就能看出格子有没有跟上）。
    var cellIndicesForTesting: [Int] {
        collection.visibleItems().compactMap { collection.indexPath(for: $0)?.item }.sorted()
    }
    /// Test hook: internal state behind the thumbnail scheduler.
    var diagnosticForTesting: String {
        "active=\(isActive) paused=\(thumbnails.isPausedForTesting) collectionBounds=\(Int(collection.bounds.width))x\(Int(collection.bounds.height)) clip=\(Int(scroll.contentView.bounds.width))x\(Int(scroll.contentView.bounds.height)) subview=\(view.superview != nil)"
    }
    /// Test hook: the collage a folder tile is showing right now.
    func folderPreviewForTesting(at index: Int) -> CGImage? {
        guard let cell = collection.item(at: IndexPath(item: index, section: 0)) as? MediaGridItem else { return nil }
        return cell.folderPreviewImage
    }
    func thumbnail(at index: Int) -> CGImage? {
        guard let item = session.item(at: index) else { return nil }
        return thumbnails.preview(at: index, matching: item)?.image
    }

    /// Do not turn hunting around a zoom boundary into thumbnail demand.
    func pinchImage(at index: Int, item: MediaItem) -> CGImage? {
        guard item.isDirectory else {
            return item.kind.hasPoster ? thumbnails.preview(at: index, matching: item)?.image : nil
        }
        return folderPreviews.cachedPreview(folder: item.url, quadrant: currentFolderQuadrant(),
                                            folderModified: item.modifiedInterval)?.image
    }

    override func loadView() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        container.wantsLayer = true
        view = container
        let layout = GridLayout()
        layout.columns = zoom.columns
        layout.gap = zoom.gap
        layout.captionHeight = effectiveCaptionHeight
        layout.sectionInset = edges
        collection.frame = container.bounds
        collection.autoresizingMask = [.width]
        collection.collectionViewLayout = layout
        collection.onOpen = { [weak self] index in
            guard let self, let item = self.session.item(at: index) else { return }
            let group = self.groupBeforeClick
            self.groupBeforeClick = nil
            let restore = group?.index == index && self.session.selection == IndexSet(integer: index)
                ? group?.selection : nil
            self.browser?.activateItem(item, restoring: restore)
        }
        collection.photoHitTest = { [weak self] point in self?.photoIndex(at: point) }
        collection.zoomIsSettling = { [weak self] in self?.pinch.isSettling == true }
        collection.onClick = { [weak self] index, flags in
            self?.handleModifiedClick(index: index, flags: flags) ?? false
        }
        collection.onSingleClick = { [weak self] index in
            guard let self, self.session.selection.contains(index), self.session.selection.count > 1 else { return }
            self.groupBeforeClick = (index, self.session.selection)
            self.session.select(index: index)
        }
        collection.dragItems = { [weak self] index, point in
            self?.fileDragItems(at: index, pointer: point)
        }
        collection.onCancelMarquee = { [weak self] in self?.clearMarqueePreview() }
        collection.onEmptyClick = { [weak self] in self?.handleEmptyClick() }
        collection.onMarqueeSelect = { [weak self] rect, flags, phase in
            self?.selectPhotos(in: rect, flags: flags, phase: phase)
        }
        collection.dataSource = self
        collection.delegate = self
        collection.isSelectable = true
        collection.allowsMultipleSelection = true
        collection.backgroundColors = [Theme.canvas]
        collection.register(MediaGridItem.self, forItemWithIdentifier: MediaGridItem.identifier)
        collection.setAccessibilityLabel(L("缩略图"))
        collection.registerForDraggedTypes(MediaDrag.dropTypes)
        menuProvider = { [weak self] item in
            guard let self, let browser = self.browser else { return nil }
            return MediaContextMenu.make(browser: browser, clickedItem: item)
        }
        scroll.frame = container.bounds
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = collection
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = true
        scroll.backgroundColor = Theme.canvas
        scroll.autohidesScrollers = true
        container.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: container.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        // 文档视图保持传统 frame + `.width` 自动跟随，不挂 Auto Layout 约束：
        // 避免 AppKit 把 NSCollectionView 及其 20+ 可见格子注册进窗口根 NSISEngine，消除改宽时逐帧求解百条 autoresizing 约束。
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled),
            name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        NotificationCenter.default.addObserver(self, selector: #selector(clipResized),
            name: NSView.frameDidChangeNotification, object: scroll.contentView)
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                     NSColor.systemColorsDidChangeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(selectionColorsChanged(_:)),
                                                   name: name, object: nil)
        }
        scroll.contentView.postsBoundsChangedNotifications = true
        scroll.contentView.postsFrameChangedNotifications = true
    }

    /// A non-overlay scroller can take space *after* the parent controller
    /// finishes layout. Update the row pitch before measuring a zoom anchor.
    @objc private func clipResized() {
        guard let layout = collection.collectionViewLayout as? GridLayout,
              abs(layout.collectionViewContentSize.width - scroll.contentView.bounds.width) > 0.05 else { return }
        view.needsLayout = true
    }

    @objc private func selectionColorsChanged(_ note: Notification) {
        if let window = note.object as? NSWindow, window !== collection.window { return }
        if note.name == NSWindow.didResignKeyNotification { collection.cancelMarquee() }
        collection.refreshSelectionColors()
    }

    private func syncCollectionWidthToClipView() {
        let clipWidth = scroll.contentView.bounds.width
        if clipWidth > 0, abs(collection.frame.width - clipWidth) > 0.05 {
            collection.setFrameSize(NSSize(width: clipWidth, height: collection.frame.height))
        }
    }

    private var needsWidthResize: Bool {
        let width = scroll.contentView.bounds.width > 0 ? scroll.contentView.bounds.width : collection.bounds.width
        return abs(zoom.photoArea(in: width) - appliedGeometry.area) > 0.05 ||
            abs((collection.collectionViewLayout?.collectionViewContentSize.width ?? width) - width) > 0.05
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        guard !isTransitioning, isActive || renderedRevision == session.listingRevision else { return }
        syncCollectionWidthToClipView()
        let width = scroll.contentView.bounds.width > 0 ? scroll.contentView.bounds.width : collection.bounds.width
        let area = zoom.photoArea(in: width)
        let structuralChange = appliedGeometry.columns != zoom.columns
            || abs(appliedGeometry.gap - zoom.gap) > 0.001
            || abs(appliedGeometry.caption - effectiveCaptionHeight) > 0.001
        if structuralChange {
            applyGeometry()
        } else if needsWidthResize {
            applyWidthResize()
        }
        margin = max(4, zoom.columns * 2)
        let currentVisible = visibleIndexes
        let folderTier = currentVisibleFolderTier(area: area, visible: currentVisible)
        if lastLayoutDemand.revision != renderedRevision
            || lastLayoutDemand.visible != currentVisible
            || lastLayoutDemand.folderTier != folderTier {
            requestVisibleThumbnails()
        }
    }

    private func currentVisibleFolderTier(area: CGFloat, visible: [Int]) -> Int {
        guard visible.contains(where: { session.item(at: $0)?.isDirectory == true }) else { return 0 }
        let scale = view.window?.backingScaleFactor ?? 2
        let quadrant = max(128, Int((area * scale / 2).rounded(.up)))
        return FolderPreviewProvider.tieredQuadrant(quadrant)
    }

    private func currentFolderQuadrant(areaOverride: CGFloat? = nil) -> Int {
        let scale = view.window?.backingScaleFactor ?? 2
        let area = areaOverride ?? (collection.collectionViewLayout as? GridLayout)?.photoArea ?? appliedGeometry.area
        return max(128, Int((area * scale / 2).rounded(.up)))
    }

    /// 请求某个文件夹的拼贴，并且只在格子还指着这个文件夹时交付。
    ///
    /// 每个象限占整格的一半边长，按实际屏幕倍率请求，避免四倍的无效合成像素。
    private func applyFolderPreview(to cell: MediaGridItem, item: MediaItem) {
        let folder = item.url
        let quadrant = currentFolderQuadrant()
        let tier = FolderPreviewProvider.tieredQuadrant(quadrant)
        if cell.representedURL == folder, cell.folderRequestSize >= tier, cell.folderPreviewImage != nil {
            return
        }
        cell.folderRequestSize = tier
        folderPreviews.request(folder: folder, quadrant: quadrant, subscriber: ObjectIdentifier(cell),
                               folderModified: item.modifiedInterval,
                               isNetwork: session.volume == .network) { [weak cell] preview in
            guard let cell, cell.representedURL == folder, cell.folderRequestSize == tier else {
                return
            }
            cell.applyFolderPreview(preview?.image)
        }
    }

    private func deliverUpgradedFolderPreview(folder: URL, tier: Int, preview: FolderPreviewProvider.Preview) {
        for case let cell as MediaGridItem in collection.visibleItems()
        where cell.representedURL == folder && cell.folderRequestSize <= tier {
            cell.applyFolderPreview(preview.image)
        }
    }

    /// 墙四周的留白。
    private var edges: NSEdgeInsets {
        NSEdgeInsets(top: zoom.gap, left: zoom.gap, bottom: zoom.gap, right: zoom.gap)
    }

    /// 连续改变布局时保留同一个条目，不能每次改用新行的第一张，否则往返会累积漂移。
    /// 用户实际滚动、选择变化或目录内容变化后重新取锚点。
    private struct ScrollAnchor {
        let index: Int
        let top: CGFloat
        let atTop: Bool
        let selected: Bool

        func origin(for frame: CGRect, documentHeight: CGFloat, clip: NSClipView) -> CGFloat {
            let minimum = -clip.contentInsets.top
            let limit = max(minimum, documentHeight - clip.bounds.height + clip.contentInsets.bottom)
            let top = max(self.top, clip.contentInsets.top + 1 - frame.height)
            var target = atTop ? minimum : frame.minY - top
            if selected {
                let upper = frame.minY - clip.contentInsets.top
                let lower = frame.maxY - clip.bounds.height + clip.contentInsets.bottom
                target = lower <= upper ? min(max(target, lower), upper) : upper
            }
            return min(max(minimum, target), limit)
        }
    }
    private var geometryAnchor: ScrollAnchor?
    private var filterAnchor: BrowserSession.FilterAnchor?
    private var filteredTopItem: Int?
    private var anchoredSelection = IndexSet()
    /// 文件更新或插入会使下标变化。两个锚点都要跟随仍被选中的原文件。
    private var lastSelectedURL: URL? {
        didSet {
            // Deselecting and reselecting a member restores the same IndexSet,
            // but the most recent visible selection is now a different anchor.
            if lastSelectedURL != oldValue { geometryAnchor = nil }
        }
    }
    private var selectionAnchorURL: URL?

    private func preferredSelection(in visible: [Int]) -> Int? {
        guard let lastSelectedURL else { return nil }
        return visible.first { session.item(at: $0)?.url == lastSelectedURL }
    }

    /// The zoom preview can follow the pointer without selecting anything.
    /// Final layout still uses the toolbar's selection and top anchor rules.
    func magnify(phase: NSEvent.Phase, delta: CGFloat, at windowPoint: CGPoint) {
        if phase.contains(.began) || phase.isEmpty {
            guard isActive, !isTransitioning, !collection.isTrackingGesture,
                  !session.items.isEmpty, renderedRevision == session.listingRevision,
                  let layout = collection.collectionViewLayout as? GridLayout else { return }
            cancelZoomAnimation()
            fileTransition.finish()
            pauseBackgroundWorkForInteractiveResize()
            let visible = BrowserTransitionSource.viewport(of: scroll, in: collection)
            let anchor = anchoredSelection == session.selection ? geometryAnchor ?? scrollAnchor() : scrollAnchor()
            guard let anchor else { return }
            let atPointer: Int? = {
                guard !anchor.selected, !anchor.atTop else { return nil }
                let location = collection.convert(windowPoint, from: nil)
                guard visible.contains(location) else { return nil }
                if let item = collection.indexPathForItem(at: location) { return item.item }
                // Near a gap prefer the nearest visible tile, not a new row
                // chosen from the moving preview on every event.
                func distance(_ index: Int) -> CGFloat {
                    let box = layout.photoAreaFrame(at: index)
                    return hypot(box.midX - location.x, box.midY - location.y)
                }
                return layout.candidateIndices(in: visible).min { distance($0) < distance($1) }
            }()
            let focus = atPointer ?? anchor.index
            let keepPhoto = anchor.selected || atPointer != nil
            let photo = layout.photoAreaFrame(at: focus)
            // At the top, expansion must never push row one under the toolbar.
            let y = !keepPhoto || (focus < zoom.columns && anchor.atTop)
                ? visible.minY : min(visible.maxY, max(visible.minY, photo.midY))
            // An empty wall scales around its horizontal centre. The pointer
            // chooses neighbours but never pins a file to either edge.
            let x = anchor.selected ? photo.midX : visible.midX
            let focusFrame = anchor.selected ? layout.layoutAttributesForItem(at: IndexPath(item: focus, section: 0))?.frame : nil
            let role: GridPinchFeedback.Anchor = anchor.selected ? .selection(focus) : (atPointer == nil ? .top : .pointer)
            let pointer = atPointer.map { _ in CGPoint(x: photo.midX - visible.minX, y: visible.maxY - photo.midY) }
            pinch.begin(in: collection, tier: zoom, focus: role, anchor: CGPoint(x: x, y: y),
                        focusFrame: focusFrame, viewport: visible)
            pinch.makePreview = { [weak self] in
                guard let self, self.pressure == .normal else { return nil }
                let clip = self.scroll.contentView
                let viewport = self.collection.convert(visible, to: self.view)
                let projection = GridPinchPreview(initial: self.zoom, index: focus, scrollIndex: anchor.index,
                    viewport: viewport, count: self.session.items.count, captions: self.showsFilenames,
                    pointer: pointer) { frame, height in
                    anchor.origin(for: frame, documentHeight: height, clip: clip) + clip.contentInsets.top
                }
                projection.prepare(wall: self, session: self.session)
                return projection
            }
        }
        guard pinch.gesture != nil else { return }
        if !phase.contains(.cancelled) {
            pinch.update(delta, host: view)
        }
        guard phase.isTerminal || phase.isEmpty, let target = pinch.gesture?.target else { return }
        if phase.contains(.cancelled) || target == zoom {
            pinch.rebound(in: view)
        } else {
            // One synchronous layout and demand update, even across three tiers.
            let preview = pinch.preview
            let index = pinch.anchorIndex.flatMap { session.selection.contains($0) ? $0 : nil }
            let from = index.flatMap { index in
                preview?.displayedFrame(at: index) ??
                    (collection.item(at: IndexPath(item: index, section: 0)) as? MediaGridItem)?.displayedPhotoArea(in: view)
            }
            // Matching column numbers do not imply matching screen rows. A
            // pointer can be several rows away from the saved top photograph.
            let aligned = preview?.arrangement == target && preview?.matchesDocumentRows == true
            let inPlace = pinch.anchor == .pointer
            let area = appliedGeometry.area * pinch.scale
            withoutLayerActions {
                pinch.clear()
                zoom = target
                applyGeometry()
                pinch.land(in: collection, host: view, index: index, from: from, oldArea: area,
                           preview: inPlace || aligned ? preview : nil, inPlace: inPlace)
            }
            browser?.syncZoomSelection()
        }
    }

    func expansionTarget(at windowPoint: NSPoint) -> Int? {
        guard isActive, zoom == .three, !isTransitioning, !pinch.isSettling,
              !collection.isTrackingGesture, !fileTransition.isAnimating,
              view.layer?.animation(forKey: Self.zoomTransitionKey) == nil,
              renderedRevision == session.listingRevision else { return nil }
        let point = collection.convert(windowPoint, from: nil)
        guard let index = photoIndex(at: point), session.item(at: index)?.isPhoto == true,
              let source = transitionSource(at: index, in: collection), source.frame.contains(point)
        else { return nil }
        return index
    }

    /// 重排和视口定位在同一帧完成，随后对视口做苹果相册式的原地交叉淡入淡出过渡（照片不跨行斜飞）。
    /// 文档高度改变时 AppKit 也会约束滚动位置，因此不能再给 clip.bounds 加滚动动画。
    /// 比例切换的图片裁切动画走独立路径，不经过这里。
    private func applyGeometry(animated: Bool = false) {
        guard isViewLoaded, !isTransitioning,
              let layout = collection.collectionViewLayout as? GridLayout else { return }
        collection.cancelMarquee()
        fileTransition.finish()
        let animate = animated && view.window != nil && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        cancelZoomAnimation()
        syncCollectionWidthToClipView()
        if anchoredSelection != session.selection {
            geometryAnchor = nil
            anchoredSelection = session.selection
        }
        let anchor = geometryAnchor ?? scrollAnchor()
        geometryAnchor = anchor
        isTransitioning = true
        lastScrollSample = nil
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            layout.configure(columns: zoom.columns, gap: zoom.gap,
                             captionHeight: effectiveCaptionHeight,
                             sectionInset: edges)
            layout.prepare()
            appliedGeometry = (zoom.columns, zoom.gap, layout.photoArea, effectiveCaptionHeight)
            // 改列数会让旧视口中的格子脱离新可见集合。单靠 invalidateLayout 在真实窗口
            // 留下过旧尺寸的格子重影；同步重装可见格子，像素仍从现有内存缓存取得。
            // 比例切换不经过这里，不重装格子。
            suppressSelectionCallback = true
            fullReloadCountForTesting += 1
            collection.reloadData()
            if let anchor {
                // Set the new extent and anchor before AppKit materializes rows.
                // At a large offset the old viewport can be a completely different
                // set of images. Discard its overdraw, then let AppKit grow a
                // fresh prepared region at idle, as it does for normal scrolling.
                let height = layout.collectionViewContentSize.height
                if abs(collection.frame.height - height) > 0.5 {
                    collection.setFrameSize(NSSize(width: collection.frame.width, height: height))
                }
                restoreScrollAnchor(anchor)
                collection.prepareContent(in: collection.visibleRect)
                collection.preparedContentRect = collection.visibleRect
            }
            suppressSelectionCallback = false
            collection.layoutSubtreeIfNeeded()
            // A scroller may just have appeared or disappeared. Constrain
            // once more against the final clip size in this same transaction.
            restoreScrollAnchor(anchor)
            // 定位后让新进入视口的格子也在本帧完成布局。
            collection.layoutSubtreeIfNeeded()
            restoreSelection()
        }
        if animate { animateZoomCrossDissolve() }
        isTransitioning = false
        requestVisibleThumbnails()
    }

    /// 侧栏开合或拖拽窗口边缘只改变可用宽度（列数、缝隙、文件名标题带均不变）：
    /// 直接失效布局并就地更新现有可见格子的 frame 与圆角，不在动画的每一帧调 `reloadData()` 拆装整个视图树。
    private func applyWidthResize() {
        guard isViewLoaded, !isTransitioning,
              let layout = collection.collectionViewLayout as? GridLayout else { return }
        pinch.clear()
        collection.cancelMarquee()
        fileTransition.finish()
        cancelZoomAnimation()
        syncCollectionWidthToClipView()
        if anchoredSelection != session.selection {
            geometryAnchor = nil
            anchoredSelection = session.selection
        }
        let anchor = geometryAnchor ?? scrollAnchor()
        geometryAnchor = anchor
        isTransitioning = true
        lastScrollSample = nil
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            layout.invalidateLayout()
            layout.prepare()
            appliedGeometry = (zoom.columns, zoom.gap, layout.photoArea, effectiveCaptionHeight)
            let newDocHeight = layout.collectionViewContentSize.height
            if abs(newDocHeight - collection.frame.height) > 0.5 {
                collection.setFrameSize(NSSize(width: collection.bounds.width, height: newDocHeight))
            }
            restoreScrollAnchor(anchor)
            collection.layoutSubtreeIfNeeded()
            for case let cell as MediaGridItem in collection.visibleItems() {
                cell.applyPhotoArea(layout.photoArea, zoom: zoom, style: style)
            }
        }
        isTransitioning = false
    }

    private var zoomAnimationGeneration = 0

    private func cancelZoomAnimation() {
        zoomAnimationGeneration += 1
        view.layer?.removeAnimation(forKey: Self.zoomTransitionKey)
    }

    /// 苹果相册式档位缩放过渡：旧列数视口与锚定后的新列数视口在原地通过 GPU 交叉淡入淡出，
    /// 彻底消除换行照片在屏幕上斜向飞来飞去；连续点击时由 WindowServer 从当前合成帧平滑接续。
    private func animateZoomCrossDissolve() {
        guard let layer = view.layer else { return }
        let generation = zoomAnimationGeneration
        let transition = CATransition()
        transition.type = .fade
        transition.duration = GridAnimation.zoomDuration
        transition.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(transition, forKey: Self.zoomTransitionKey)
        DispatchQueue.main.asyncAfter(deadline: .now() + GridAnimation.zoomDuration) { [weak self] in
            guard let self, self.zoomAnimationGeneration == generation else { return }
            self.cancelZoomAnimation()
        }
    }

    var browsingAnchor: Int? {
        guard isViewLoaded, renderedRevision == session.listingRevision else { return nil }
        return scrollAnchor()?.index
    }

    private func scrollAnchor() -> ScrollAnchor? {
        let clip = scroll.contentView
        let offset = clip.bounds.minY
        guard let layout = collection.collectionViewLayout else { return nil }
        // Selection and fallback must agree on which rows are below the toolbar.
        let exposed = visibleIndexes
        let selected = exposed.filter(session.selection.contains)
        let preferred = preferredSelection(in: selected) ?? selected.first
        guard let index = preferred ?? exposed.first,
              let attribute = layout.layoutAttributesForItem(at: IndexPath(item: index, section: 0))
        else { return nil }
        return ScrollAnchor(index: index, top: attribute.frame.minY - offset,
                            atTop: offset <= -clip.contentInsets.top + 0.5, selected: preferred != nil)
    }

    func captureFilterAnchor() {
        guard isViewLoaded, renderedRevision == session.listingRevision,
              !session.items.isEmpty, let layout = collection.collectionViewLayout else { return }
        let viewport = BrowserTransitionSource.viewport(of: scroll, in: collection)
        let visible = layout.layoutAttributesForElements(in: viewport)
            .compactMap { $0.indexPath?.item }.sorted()
        let selected = visible.filter(session.selection.contains)
        let preferred = preferredSelection(in: selected)
        // 反复勾选、取消时同一文件可能换列。仍在首行就沿用它，避免每次往前漂一行。
        let retained = filteredTopItem.flatMap { index in
            visible.first.map { $0 / zoom.columns == index / zoom.columns } == true ? index : nil
        }
        guard let index = preferred ?? selected.first ?? retained ?? visible.first, session.items.indices.contains(index),
              let frame = layout.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame else { return }
        filterAnchor = .init(items: session.items, index: index, top: frame.minY - viewport.minY)
    }

    private func restoreScrollAnchor(_ anchor: ScrollAnchor?) {
        guard let anchor,
              let layout = collection.collectionViewLayout,
              let attribute = layout.layoutAttributesForItem(at: IndexPath(item: anchor.index, section: 0))
        else { return }
        let clip = scroll.contentView
        let docHeight = layout.collectionViewContentSize.height > 0
            ? layout.collectionViewContentSize.height
            : collection.frame.height
        let target = anchor.origin(for: attribute.frame, documentHeight: docHeight, clip: clip)
        clip.setBoundsOrigin(NSPoint(x: 0, y: target))
        scroll.reflectScrolledClipView(clip)
    }

    private var scrollRequestScheduled = false
    private var latestProjectedLanding: [Int] = []

    @objc private func scrolled() {
        guard isActive, !isTransitioning else { return }
        waitingForScroll = false
        pinch.clear()
        collection.clearMotionClick()
        fileTransition.finish()
        filteredTopItem = nil
        cancelZoomAnimation()
        geometryAnchor = nil
        latestProjectedLanding = projectedLanding()
        if let key = restoredDirectoryKey, !key.isEmpty, !session.items.isEmpty, !session.isLoading {
            if currentOffset > minimumOffset + 1 {
                scrollOffsets[key] = currentOffset
            } else {
                scrollOffsets[key] = nil
            }
        }
        thumbnails.notifyUserInteraction()
        folderPreviews.notifyUserInteraction()
        guard !scrollRequestScheduled else { return }
        scrollRequestScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scrollRequestScheduled = false
            guard !self.isTransitioning else { return }
            self.collection.refreshMarquee()
            self.requestVisibleThumbnails(extra: self.latestProjectedLanding)
        }
    }

    /// 快速滚动时的落点预热。
    ///
    /// 拖动滚动条高速掠过时，视野里的格子还没来得及要图就被换掉了，于是"停在哪里，哪里先空一片、
    /// 再刷出来"——实测那一屏要读盘时是 200–1700 ms。这里按当前滚动速度外推 120 ms 之后的落点，
    /// 提前把那几行排进队列；等你真的停在那里，像素已经在手上（内存命中 → 0 毫秒）。
    ///
    /// 只在**明显快速**的滚动上做（每秒 1200 点以上），慢慢滚和键盘翻页不预读，免得白发任务。
    private var lastScrollSample: (time: CFTimeInterval, offset: CGFloat)?

    private func projectedLanding() -> [Int] {
        let offset = scroll.contentView.bounds.minY
        let now = CACurrentMediaTime()
        defer { lastScrollSample = (now, offset) }
        guard let last = lastScrollSample else { return [] }
        let elapsed = now - last.time
        guard elapsed > 0.001 else { return [] }
        let velocity = (offset - last.offset) / CGFloat(elapsed)
        guard abs(velocity) > 1200 else { return [] }
        let projected = offset + velocity * 0.12
        guard let layout = collection.collectionViewLayout as? GridLayout, layout.pitchY > 0 else { return [] }
        let firstRow = max(0, Int(projected / layout.pitchY))
        let lastRow = firstRow + max(1, Int(scroll.contentView.bounds.height / layout.pitchY))
        let lower = firstRow * layout.columns
        let upper = min(session.items.count - 1, (lastRow + 1) * layout.columns - 1)
        guard lower <= upper else { return [] }
        return Array(lower...upper).filter(canShowPicture)
    }

    /// The scheduler follows the view's actual visibility, so the shell only has to add or
    /// remove the view — it can never leave the grid paused while it is on screen.
    func setLoadingAllowed(_ allowed: Bool) {
        guard allowed != isActive else { return }
        isActive = allowed
        folderPreviews.setPaused(!allowed)
        thumbnails.setPaused(!allowed)
        if allowed {
            refreshLiveBadges()
            for case let cell as MediaGridItem in collection.visibleItems() {
                cell.resumeDurationIfNeeded()
            }
            requestVisibleThumbnails()
        } else {
            pinch.clear()
            groupBeforeClick = nil
            pendingFileChange = nil
            // 大图展开时照片墙仍在背景淡出，让其余照片完成正在进行的补位。
            if browser?.singleControllerIsVisible != true { fileTransition.finish() }
            collection.cancelMarquee()
            clearMarqueePreview()
            folderPreviews.setVisibleFolders([])
        }
    }


    /// 由可见格子算出要请求的索引区间；`nil` 表示没有可请求的范围。
    ///
    /// 抽成独立函数是因为这里崩过一次：网格可能还报着**上一个目录**的可见格子（点「返回」
    /// 回到一个更小的目录时正是如此），而会话里的列表已经变短。旧的写法算出
    /// `first - margin > count - 1`，于是构造出反向区间，`Array(lower...upper)` 直接触发
    /// 断言崩溃。任何越界索引都必须先夹回当前列表范围。
    static func thumbnailRange(first: Int, last: Int, count: Int, margin: Int) -> ClosedRange<Int>? {
        guard count > 0 else { return nil }
        let lastIndex = count - 1
        let lower = max(0, min(min(first, last), lastIndex) - margin)
        let upper = min(lastIndex, min(max(first, last), lastIndex) + margin)
        guard lower <= upper else { return nil }
        return lower...upper
    }

    private var waitingForScroll = false

    /// A user who just emptied the cache should not immediately warm the whole folder.
    func deferBackgroundWarmup() { waitingForScroll = true }

    func requestVisibleThumbnails(extra: [Int] = []) {
        guard isActive, !isTransitioning else { return }
        guard !session.items.isEmpty else {
            lastLayoutDemand = (renderedRevision, [], 0)
            thumbnails.request(indices: []); folderPreviews.setVisibleFolders([]); return
        }
        let visible = visibleIndexes
        let layout = collection.collectionViewLayout as? GridLayout
        let area = layout?.photoArea ?? appliedGeometry.area
        let quadrant = currentFolderQuadrant(areaOverride: area)
        let isNetwork = session.volume == .network
        lastLayoutDemand = (renderedRevision, visible, currentVisibleFolderTier(area: area, visible: visible))
        let height = scroll.contentView.bounds.height
        let allowMargin = pressure.allowsPrefetch && !waitingForScroll
        let margin = allowMargin ? self.margin : 0

        if let first = visible.first, let last = visible.last,
           let range = Self.thumbnailRange(first: first, last: last,
                                           count: session.items.count, margin: margin) {
            let orderedIndices = visibleFirstOrder(visible: visible,
                                                   lower: range.lowerBound,
                                                   upper: range.upperBound)
            // NAS 上只把可见文件夹列为前台工作，邻近拼贴等到滚动停稳后再采样。
            let activeFolders = (isNetwork ? visible : orderedIndices).compactMap { session.item(at: $0) }.filter(\.isDirectory)
            folderPreviews.setVisibleFolders(Set(activeFolders.map(\.url)))
            let visibleSet = Set(visible)
            for index in visible {
                guard let media = session.item(at: index), media.isDirectory,
                      let cell = collection.item(at: IndexPath(item: index, section: 0)) as? MediaGridItem else { continue }
                applyFolderPreview(to: cell, item: media)
            }
            if allowMargin {
                warmFolders(orderedIndices.dropFirst(visible.count), quadrant: quadrant, isNetwork: isNetwork)
            }
            let onScreen = orderedIndices.filter(canShowPicture)
            let visibleCount = onScreen.prefix(while: visibleSet.contains).count
            thumbnails.request(indices: onScreen + (allowMargin ? extra : []),
                               visibleCount: visibleCount, prefetchFrom: isNetwork || !allowMargin ? nil : range.upperBound + 1)
            return
        }
        // Nothing is laid out yet (or the view has no size): estimate how many cells the
        // viewport holds and ask for those, so the first paint has real images instead of
        // waiting for a second layout pass that may never come.
        let columns = layout?.columns ?? zoom.columns
        let rows = max(1, layout.map { Int((height - $0.sectionInset.top - $0.sectionInset.bottom) / ($0.photoArea + $0.gap)) } ?? 3)
        let count = min(session.items.count, max(12, columns * max(rows, 1) + margin))
        let headFolders = (0..<(isNetwork ? 0 : count)).compactMap { session.item(at: $0) }.filter(\.isDirectory)
        folderPreviews.setVisibleFolders(Set(headFolders.map(\.url)))
        for media in headFolders {
            folderPreviews.request(folder: media.url, quadrant: quadrant,
                                   subscriber: "head:\(media.url.browsingPath)",
                                   folderModified: media.modifiedInterval,
                                   isNetwork: isNetwork) { _ in }
        }
        thumbnails.request(indices: (0..<count).filter(canShowPicture))
    }

    private func warmFolders(_ margin: ArraySlice<Int>, quadrant: Int, isNetwork: Bool) {
        let near = margin.compactMap { session.item(at: $0) }.filter(\.isDirectory)
        if isNetwork {
            let targets = near.map { FolderPreviewProvider.PrefetchTarget(folder: $0.url, modified: $0.modifiedInterval) }
            folderPreviews.setPrefetchFolders(targets, quadrant: quadrant, isNetwork: true)
            return
        }
        for folder in near {
            folderPreviews.request(folder: folder.url, quadrant: quadrant,
                                   subscriber: "margin:\(folder.url.browsingPath)",
                                   folderModified: folder.modifiedInterval) { _ in }
        }
        // 目录始终排在文件前。仅在新清单或拼贴像素档位变化时登记本地预热，
        // 不在每一个滚动事件和选择刷新里遍历几万份照片。
        let tier = FolderPreviewProvider.tieredQuadrant(quadrant)
        guard localPrefetchTier != tier else { return }
        localPrefetchTier = tier
        let targets = session.items.prefix(while: \.isDirectory).map {
            FolderPreviewProvider.PrefetchTarget(folder: $0.url, modified: $0.modifiedInterval)
        }
        folderPreviews.setPrefetchFolders(targets, quadrant: quadrant, isNetwork: false)
    }

    /// 墙能画出画面的条目：图片、RAW，以及能取到一帧的视频。
    private func canShowPicture(_ index: Int) -> Bool {
        guard let item = session.item(at: index), !item.isDirectory else { return false }
        return item.kind.hasPoster
    }

    private func resetThumbnailDemand() {
        let items = session.items
        // 视频取帧要按关键帧寻道，留在视口附近才请求。静态图候选只在清单变化时计算。
        localPrefetchTier = nil
        if items.isEmpty {
            folderPreviews.setPrefetchFolders([], quadrant: 0, isNetwork: session.volume == .network)
        }
        let stills = session.volume == .network ? IndexSet() : session.stillIndices
        thumbnails.configureMediaDecoding(volume: session.volume, tier: .large)
        thumbnails.reset(items: items, prefetching: stills)
    }

    /// 取消在途请求，保留屏幕上正在展示的照片。直到下次交互才重新产生请求。
    func clearCachedPreviews() {
        resetThumbnailDemand()
        folderPreviews.reset()
        renderedRevision = -1
        lastLayoutDemand.revision = -1
    }

    /// Even an unchanged folder mtime must not preserve a cell's old collage.
    func forgetRenderedThumbnails() {
        clearCachedPreviews()
        guard isViewLoaded else { return }
        for case let cell as MediaGridItem in collection.visibleItems() {
            if cell.representedURL?.hasDirectoryPath == true { cell.forgetFolderPreview() }
        }
        lastLayoutDemand = (-1, [], 0)
        reload()
    }

    /// The pipeline has to know which URLs exist before any index means anything.
    private var loadedRevision = -1
    private var loadedVolume: VolumeKind?
    private var renderedRevision = -1

    /// 每个目录记住自己上次滚到哪儿。
    ///
    /// 从子目录返回父目录时，父目录是重新枚举的（列表变了、`updateFiles` 换了数据），集合视图于是
    /// 回到顶部——而人的预期是"回到我刚才看的那一片"。这里按目录路径记下偏移，换目录时存旧的、
    /// 装新的。只记路径和数字，不记任何文件内容，目录删了也无所谓。
    private var scrollOffsets = ScrollHistory()
    private var scrollOffsetKey: String?
    /// 已经为哪个目录恢复过进入时的滚动位置：同一目录内排序、筛选或刷新绝不再套用历史滚动位置。
    private var restoredDirectoryKey: String?

    private var currentOffset: CGFloat { scroll.contentView.bounds.minY }
    /// 视口真正能停的最上面：透明工具栏盖住的那 52 点不算内容，顶部是 `-contentInsets.top`。
    private var minimumOffset: CGFloat { -scroll.contentView.contentInsets.top }
    /// 视口能停的最下面（文档末尾 + 底部留白）。
    private var maximumOffset: CGFloat {
        max(minimumOffset, collection.frame.height - scroll.contentView.bounds.height
            + scroll.contentView.contentInsets.bottom)
    }

    private func rememberScrollOffset() {
        // 停在顶部就当作"没滚过"：换目录时新目录会先把视口放到顶部，如果把那个位置也记下来，
        // 就会把上一次真正滚到的位置覆盖掉（实测：重进目录直接回到顶部，记忆失效）。
        guard let key = scrollOffsetKey, currentOffset > minimumOffset + 1 else { return }
        scrollOffsets[key] = currentOffset
    }

    /// 目录内容变了之后，把用户上次在这个目录的位置放回去。
    ///
    /// 用 `scrollToItems`，**不是**直接改 `clip` 的偏移——这是 2026-09-15 那条"点进目录是空白，
    /// 滑动一下才出来"的根因。程序平移视口不会让 `NSCollectionView` 重建格子：它只为平移**之前**
    /// 那块矩形建过格子，新露出来的那一行要等下一次滚动才 materialize。实测重进一个记住位置的
    /// 目录时少一整行；跨度更大时（从别处进来、两边行数差得多）整个视口都可能是空的。走 AppKit
    /// 自己的滚动入口才会为新视口建格子（同一目录探测：直接改偏移 20 格，`scrollToItems` 30 格）。
    ///
    /// 代价是位置按行对齐而不是精确到点：记下的是"上次在第几行附近"，回来时那一行的第一格贴到
    /// 工具栏下方。"回到刚才看的那一片"本来也不要求亚像素。
    ///
    /// 另外两条同样是必需的：偏移要夹进**新文档**的范围（旧目录滚得深、新目录短时，照搬旧数字
    /// 会把视口停在文档之外），没记过的目录一律回顶部（不能沿用上一个目录的偏移）。
    private func restoreScrollOffset() {
        let key = session.directory?.browsingPath ?? ""
        if key != restoredDirectoryKey {
            scrollOffsetKey = key
        }
        guard !session.items.isEmpty, isViewLoaded else { return }
        guard restoredDirectoryKey != key else { return }
        restoredDirectoryKey = key
        // 先让新列表把布局算完，否则此刻还不知道一行有多高。
        collection.layoutSubtreeIfNeeded()
        let target = min(max(minimumOffset, scrollOffsets[key] ?? minimumOffset), maximumOffset)
        guard abs(target - currentOffset) > 0.5 else { return }
        // 顺序是**先滚、再重装**：`NSCollectionView` 是按"重装那一刻的可见矩形"建格子的，
        // `reloadData()` 之后立刻滚动，它随后会用滚动**之前**的矩形把新条目装一遍，新视口的格子
        // 根本没建出来——屏幕上就是一面空墙，用户滚一下才补齐（2026-09-15 用户报的那一幕；
        // 探测里布局说可见 15…39，实际格子停在 0…19）。滚完再 `reloadData()` 一次，它才按当前
        // 视口建格子。
        guard let layout = collection.collectionViewLayout as? GridLayout, layout.pitchY > 0 else { return }
        // AppKit leaves a few points of the gap above a row aligned with .top.
        // Use the first exposed row, including the gap immediately before it.
        let usableTop = target + scroll.contentView.contentInsets.top
        let row = max(0, Int((usableTop / layout.pitchY).rounded(.down)))
        let index = min(max(0, session.items.count - 1), row * max(1, layout.columns))
        collection.scrollToItems(at: [IndexPath(item: index, section: 0)], scrollPosition: .top)
        scroll.reflectScrolledClipView(scroll.contentView)
        fullReloadCountForTesting += 1
        collection.reloadData()
        collection.layoutSubtreeIfNeeded()
    }

    func invalidateFolderPreviews(_ folders: Set<URL>) {
        changedSubfolders.formUnion(folders)
    }

    func retryNetworkFailures(_ urls: Set<URL>) {
        thumbnails.retryNetworkFailures(urls)
        let folders = urls.filter(\.hasDirectoryPath)
        guard !folders.isEmpty else { return }
        folderPreviews.invalidate(folders)
        requestVisibleThumbnails()
    }

    func synchronizeBackgroundListing() {
        guard isViewLoaded, view.superview != nil, !isActive,
              renderedRevision != session.listingRevision || loadedVolume != session.volume else { return }
        reload()
    }

    func updateFiles() {
        let currentKey = session.directory?.browsingPath ?? ""
        let changingDirectory = scrollOffsetKey != nil && scrollOffsetKey != currentKey
        if changingDirectory {
            rememberScrollOffset()
            restoredDirectoryKey = nil
            filterAnchor = nil
        }
        if !session.isLoading, !changedSubfolders.isEmpty {
            // 等父目录重读完毕再请求，不能拿写入前的目录时间去保存新拼贴。
            folderPreviews.invalidate(changedSubfolders)
            for case let cell as MediaGridItem in collection.visibleItems() {
                guard let url = cell.representedURL, changedSubfolders.contains(url) else { continue }
                cell.forgetFolderPreview()
                if loadedRevision == session.listingRevision,
                   let index = collection.indexPath(for: cell)?.item {
                    reloadItemIfVisible(index)
                }
            }
            changedSubfolders.removeAll()
            localPrefetchTier = nil
        }
        guard loadedRevision != session.listingRevision || loadedVolume != session.volume else { return }
        pinch.clear()
        loadedRevision = session.listingRevision
        loadedVolume = session.volume
        waitingForScroll = false
        cancelZoomAnimation()
        collection.cancelMarquee()
        clearMarqueePreview()
        geometryAnchor = nil
        lastScrollSample = nil
        latestProjectedLanding = []
        groupBeforeClick = nil
        if changingDirectory || session.selection.isEmpty {
            selectionAnchorURL = nil
            lastSelectedURL = nil
        }
        filteredTopItem = nil
        if changingDirectory || scrollOffsetKey == nil {
            folderPreviews.reset()
        }
        resetThumbnailDemand()
    }

    func reload() {
        defer { picturesForFileChange.removeAll(keepingCapacity: true) }
        updateFiles()
        var motion: (GridFileTransition.Change, GridFileTransition.Snapshot)?
        if pendingFileChange == nil, filterAnchor == nil,
           let changes = session.replacements(since: renderedRevision),
           collection.numberOfItems(inSection: 0) == session.items.count {
            // 混合成功和失败的删除会立即核对目录。另一张照片被改写，
            // 不应使已经开始的补位、淡出和视口全部回到终点。
            renderedRevision = session.listingRevision
            for path in collection.indexPathsForVisibleItems() where changes.contains(path.item) {
                reloadItemIfVisible(path.item)
            }
            refreshLiveBadges()
        } else if renderedRevision != session.listingRevision {
            if let change = pendingFileChange, change.canAnimate, change.newCount == session.items.count,
               filterAnchor == nil, session.loadError == nil,
               isActive, view.window?.isVisible == true, !collection.isTrackingGesture,
               pressure == .normal, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                motion = (change, fileTransition.capture(change, collection: collection, host: view))
            }
            pendingFileChange = nil
            fileTransition.finish()
            renderedRevision = session.listingRevision
            lastLayoutDemand = (-1, [], 0)
            if let anchor = filterAnchor, let index = session.filterTarget(for: anchor) {
                filterAnchor = nil
                reloadAfterFiltering(index: index, top: anchor.top)
            } else {
                suppressSelectionCallback = true
                fullReloadCountForTesting += 1
                collection.reloadData()
                suppressSelectionCallback = false
                collection.layoutSubtreeIfNeeded()
                restoreScrollOffset()
            }
        } else if !session.isLoading { pendingFileChange = nil }
        restoreSelection()
        if let (change, snapshot) = motion {
            scroll.layoutSubtreeIfNeeded()
            collection.layoutSubtreeIfNeeded()
            // A new last row can show a non-overlay scrollbar. Resolve that width
            // before installing motion or the next layout cancels it in the first frame.
            if needsWidthResize { applyWidthResize() }
            fileTransition.start(snapshot, change: change, collection: collection, host: view)
        }
        requestVisibleThumbnails()
    }

    private func reloadAfterFiltering(index: Int, top: CGFloat) {
        // 查询新布局、移动视口和重建格子在同一事务内完成，期间不为旧偏移发出缩略图请求。
        isTransitioning = true
        suppressSelectionCallback = true
        defer {
            suppressSelectionCallback = false
            isTransitioning = false
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        func position() {
            restoreScrollAnchor(ScrollAnchor(index: index, top: top + scroll.contentView.contentInsets.top,
                                             atTop: false, selected: false))
        }
        func reloadCells() {
            fullReloadCountForTesting += 1
            collection.reloadData()
            collection.layoutSubtreeIfNeeded()
        }
        // 缩短前先移到目标行，避免系统把旧偏移截断到底部。清除筛选或滚动条
        // 显隐时，新的文档高度和列宽要等布局后才可用，按最终几何同步完成定位。
        if session.items.count < collection.numberOfItems(inSection: 0) { position() }
        reloadCells()
        let offset = currentOffset
        position()
        if abs(currentOffset - offset) > 0.5 { reloadCells() }
        filteredTopItem = index
        if session.selection.contains(index) { lastSelectedURL = session.item(at: index)?.url }
        rememberScrollOffset()
    }

    func refreshLiveBadges() {
        guard isViewLoaded, view.window != nil else { return }
        for case let cell as MediaGridItem in collection.visibleItems() {
            guard let index = collection.indexPath(for: cell)?.item, let item = session.item(at: index),
                  cell.representedURL == item.url else { continue }
            cell.setLiveBadge(session.photoCatalog.isLiveComponent(item))
        }
    }

    /// 过渡层暂时独占这张照片。按 URL 而非行列跟踪，新建和复用的格子也要遵守。
    private var detailTransitionURL: URL?
    func setDetailTransitionURL(_ url: URL?) {
        detailTransitionURL = url
        for case let cell as MediaGridItem in collection.visibleItems() {
            cell.updateTransitionVisibility(url)
        }
    }

    /// Called when one thumbnail lands: repaint just that cell instead of the whole wall.
    func reloadItemIfVisible(_ index: Int) {
        guard index < session.items.count else { return }
        let path = IndexPath(item: index, section: 0)
        guard collection.indexPathsForVisibleItems().contains(path) else { return }
        if let cell = collection.item(at: path) as? MediaGridItem, let media = session.item(at: index) {
            let area = (collection.collectionViewLayout as? GridLayout)?.photoArea ?? 0
            cell.applyMetrics(zoom, style: style,
                              photoArea: area,
                              showsFilenames: showsFilenames)
            let cachedCollage = media.isDirectory
                ? folderPreviews.cachedPreview(folder: media.url, quadrant: currentFolderQuadrant(areaOverride: area),
                                               folderModified: media.modifiedInterval)?.image
                : nil
            cell.configure(item: media, thumbnail: thumbnails.preview(at: index, matching: media)?.image, folderCollage: cachedCollage,
                           isLive: session.photoCatalog.isLiveComponent(media))
            cell.updateTransitionVisibility(detailTransitionURL)
            if isActive, media.isDirectory { applyFolderPreview(to: cell, item: media) }
        }
    }

    func scrollToSelection() {
        guard let index = session.selection.first else { return }
        revealItem(at: index)
    }

    /// Do not realign a visible tile on return, even when part of it is clipped.
    /// For a different photo outside the viewport, let AppKit materialize its row.
    func revealItem(at index: Int) {
        guard session.items.indices.contains(index), index < collection.numberOfItems(inSection: 0) else { return }
        let path = IndexPath(item: index, section: 0)
        let viewport = BrowserTransitionSource.viewport(of: scroll, in: collection)
        if let cell = collection.item(at: path) as? MediaGridItem,
           cell.representedURL == session.items[index].url, cell.photoFrameInCollection.intersects(viewport) {
            return
        }
        collection.scrollToItems(at: [path], scrollPosition: .nearestHorizontalEdge)
        collection.layoutSubtreeIfNeeded()
    }

    func transitionSource(at index: Int, in container: NSView, fallback: CGImage? = nil) -> BrowserTransitionSource? {
        guard let item = session.item(at: index), item.isDisplayable,
              let window = collection.window, container.window === window else { return nil }
        let path = IndexPath(item: index, section: 0)
        let viewport = BrowserTransitionSource.viewport(of: scroll, in: container)
        if let cell = collection.item(at: path) as? MediaGridItem, cell.representedURL == item.url,
           let source = cell.transitionSource(in: container, fallback: fallback) {
            return fileTransition.presentedSource(source, of: cell, in: container).clipped(to: viewport)
        }
        // After paging a long way, AppKit may still be recycling the old rows.
        // Use the new layout and the detail's pixels, never another URL's image.
        guard let image = fallback, let layout = collection.collectionViewLayout as? GridLayout,
              let tile = layout.layoutAttributesForItem(at: path)?.frame else { return nil }
        let box = CGRect(x: tile.minX, y: collection.isFlipped ? tile.minY : tile.maxY - layout.photoArea,
                         width: layout.photoArea, height: layout.photoArea)
        let full = BrowserTransitionSource.imageRect(for: image, in: box, fill: style == .square)
        let source = BrowserTransitionSource(image: image, frame: collection.convert(full.intersection(box), to: container),
                                             imageFrame: collection.convert(full, to: container),
                                             cornerRadius: style.cornerRadius(for: zoom, photoArea: layout.photoArea))
        return source.clipped(to: viewport)
    }

    private var appliesLargeSelection = false
    private func restoreSelection() {
        if session.selection.isEmpty {
            selectionAnchorURL = nil
            lastSelectedURL = nil
        }
        suppressSelectionCallback = true
        defer { suppressSelectionCallback = false }
        collection.restoreSelection(session.selection)
        guard appliesLargeSelection || collection.largeSelection != nil else { return }
        appliesLargeSelection = collection.largeSelection != nil
        for case let cell as MediaGridItem in collection.visibleItems() {
            if let index = collection.indexPath(for: cell)?.item {
                cell.largeSelectionState = collection.largeSelection?.contains(index)
            }
        }
    }

    // MARK: - 点击命中与修饰键选择

    /// 辅助功能可能在滚动、筛选或窗口切换后才送达操作，必须重新核对格子的归属。
    fileprivate func perform(_ action: MediaGridItem.AccessibilityAction, for cell: MediaGridItem) -> Bool {
        guard isActive, let window = collection.window, window.attachedSheet == nil,
              !collection.isTrackingGesture, !collection.isHiddenOrHasHiddenAncestor,
              let path = collection.indexPath(for: cell), let item = session.item(at: path.item),
              cell.representedURL == item.url, let browser else { return false }
        window.makeFirstResponder(collection)
        groupBeforeClick = nil
        switch action {
        case .open:
            browser.activateItem(item)
        case .select(let selected):
            if session.selection.contains(path.item) != selected {
                _ = handleModifiedClick(index: path.item, flags: .command)
            }
        }
        return true
    }

    /// 只有点在照片本体上才算点中这一格。
    ///
    /// 格子永远是正方形，而照片在「适应」下只占其中一部分：命中判定必须跟着照片轮廓走，
    /// 否则点在照片两侧／上下的留白里也会选中附近那一张。没有图的格子（占位、视频、拼贴）
    /// 轮廓就是整格，照常整格可点。
    private func photoIndex(at point: NSPoint) -> Int? {
        if fileTransition.isAnimating {
            return fileTransition.hitTest(point, in: collection)
        }
        if pinch.isSettling {
            // The selected photo can still be moving over a different row.
            // Respect its actual scale, position, crop and stacking order.
            let cells = collection.visibleItems().compactMap { $0 as? MediaGridItem }.sorted {
                ($0.view.layer?.zPosition ?? 0) > ($1.view.layer?.zPosition ?? 0)
            }
            for cell in cells where !cell.view.isHidden && cell.view.alphaValue > 0 {
                if cell.containsDisplayedPhoto(at: point) { return collection.indexPath(for: cell)?.item }
            }
            return nil
        }
        guard let path = collection.indexPathForItem(at: point) else { return nil }
        // 视图还没建出来时按整格算，宁可照旧命中，也不要莫名其妙变成"点了空白"。
        guard let cell = collection.item(at: path) as? MediaGridItem else { return path.item }
        let local = cell.view.convert(point, from: collection)
        return cell.containsPhoto(atCellPoint: local) ? path.item : nil
    }

    func quickLookIndex(at windowPoint: CGPoint) -> Int? {
        guard !fileTransition.isAnimating else { return nil }
        return photoIndex(at: collection.convert(windowPoint, from: nil))
    }

    /// Keep an existing group intact until mouse-up distinguishes a click from dragging the group.
    private func handleModifiedClick(index: Int, flags: NSEvent.ModifierFlags) -> Bool {
        groupBeforeClick = nil
        guard let url = session.item(at: index)?.url else { return true }
        if flags.contains(.shift) {
            let anchor = selectionAnchorURL.flatMap { original in
                session.selection.first { session.item(at: $0)?.url == original }
            } ?? session.selection.first ?? index
            selectionAnchorURL = session.item(at: anchor)?.url
            lastSelectedURL = url
            session.setSelection(IndexSet(integersIn: min(anchor, index)...max(anchor, index)))
            return true
        }
        if flags.contains(.command) {
            var selection = session.selection
            if selection.contains(index) {
                selection.remove(index)
                if lastSelectedURL == url || selectionAnchorURL == url {
                    let remaining = selection.integerLessThan(index) ?? selection.integerGreaterThan(index)
                    let fallback = remaining.flatMap { session.item(at: $0)?.url }
                    if lastSelectedURL == url { lastSelectedURL = fallback }
                    if selectionAnchorURL == url { selectionAnchorURL = lastSelectedURL ?? fallback }
                }
            } else {
                selection.insert(index)
                selectionAnchorURL = url
                lastSelectedURL = url
            }
            session.setSelection(selection)
            return true
        }
        selectionAnchorURL = url
        lastSelectedURL = url
        if !session.selection.contains(index) { session.select(index: index) }
        return false
    }

    /// Supply a drag image without lending AppKit the source cell itself. A
    /// cancelled file drag must not remove, move or rebuild the tile underneath.
    private func fileDragItems(at index: Int, pointer: NSPoint) -> NavigableCollectionView.DragPayload? {
        guard session.selection.contains(index), let target = session.item(at: index) else { return nil }
        let path = IndexPath(item: index, section: 0)
        let cell = collection.item(at: path) as? MediaGridItem
        let thumbnail = cell?.displayedContent(for: target)?.image
        let scale = collection.window?.backingScaleFactor ?? 2
        var preview: NSImage?
        collection.effectiveAppearance.performAsCurrentDrawingAppearance {
            preview = GridArtwork.dragPreview(for: target, thumbnail: thumbnail, scale: scale)
        }
        let size = preview?.size ?? NSSize(width: 40, height: 40)
        let frame = NSRect(x: pointer.x - size.width / 2, y: pointer.y - size.height / 2,
                           width: size.width, height: size.height)
        // One lightweight preview even for several thousand URLs. No file icon
        // lookup on the main thread, including for network files.
        let originals = session.selectedItems
        let internalOnly = target.url.isSSHLibrary && originals.contains(where: \.isDirectory)
        let items = originals.compactMap { media -> NSDraggingItem? in
            guard let writer = MediaDrag.writer(media, internalOnly: internalOnly, browser: browser) else { return nil }
            let item = NSDraggingItem(pasteboardWriter: writer)
            item.setDraggingFrame(frame, contents: media.url == target.url ? preview : nil)
            return item
        }
        guard items.count == originals.count else { return nil }
        return (items, originals)
    }

    /// 点在照片之外（格子里的留白或真正的空白）：取消选择，不选中附近那一格。
    private func handleEmptyClick() {
        groupBeforeClick = nil
        selectionAnchorURL = nil
        lastSelectedURL = nil
        guard !session.selection.isEmpty else { return }
        session.clearSelection()
    }

    /// 拖动时只看屏上格子，记录实际轮廓以便它们被回收后仍能按最终矩形判断。
    /// 不累加途经的选项，反向拖回时移出框的照片也必须落选。
    private func photoIndexes(in rect: CGRect, committing: Bool) -> IndexSet {
        guard !rect.isEmpty else { return [] }
        let layout = committing ? collection.collectionViewLayout as? GridLayout : nil
        var hits = IndexSet()
        for case let cell as MediaGridItem in collection.visibleItems() {
            guard let index = collection.indexPath(for: cell)?.item else { continue }
            let frame = cell.photoFrameInCollection
            marqueeFrames[index] = frame
            if layout == nil, frame.intersects(rect) { hits.insert(index) }
        }
        guard let layout else { return hits }
        for index in layout.candidateIndices(in: rect) {
            if let frame = marqueeFrames[index] {
                if frame.intersects(rect) { hits.insert(index) }
                continue
            }
            // 滚动条跳过的行没有生成格子。只查内存，未解码时沿用占位图的照片区。
            let area = layout.photoAreaFrame(at: index)
            guard area.intersects(rect) else { continue }
            if style == .fit, !rect.contains(CGPoint(x: area.midX, y: area.midY)),
               let image = thumbnail(at: index),
               !BrowserTransitionSource.imageRect(for: image, in: area, fill: false).intersects(rect) { continue }
            hits.insert(index)
        }
        return hits
    }

    /// 拖动只更新屏上的描边。松手一次性提交选择，修饰键始终按起拖时的选择计算。
    private func selectPhotos(in rect: CGRect, flags: NSEvent.ModifierFlags,
                              phase: NavigableCollectionView.MarqueePhase) {
        if fileTransition.isAnimating { fileTransition.finish() }
        if pinch.isSettling { pinch.clear() }
        let hits = photoIndexes(in: rect, committing: phase == .commit)
        let base = marqueeBaseSelection ?? session.selection
        let selection: IndexSet
        if flags.contains(.command) {
            selection = base.symmetricDifference(hits)
        } else if flags.contains(.shift) {
            selection = base.union(hits)
        } else {
            selection = hits
        }
        switch phase {
        case .preview:
            marqueeBaseSelection = base
            marqueePreview = selection
            updateMarqueeAppearance()
        case .commit:
            let added = hits.intersection(selection)
            selectionAnchorURL = added.first.flatMap { session.item(at: $0)?.url }
            lastSelectedURL = added.last.flatMap { session.item(at: $0)?.url }
            session.setSelection(selection)
            clearMarqueePreview()
        }
    }

    private func clearMarqueePreview() {
        marqueeBaseSelection = nil
        marqueeFrames.removeAll()
        guard marqueePreview != nil else { return }
        marqueePreview = nil
        updateMarqueeAppearance()
    }

    private func updateMarqueeAppearance() {
        for case let cell as MediaGridItem in collection.visibleItems() {
            guard let index = collection.indexPath(for: cell)?.item else { continue }
            cell.marqueeSelected = marqueePreview?.contains(index)
        }
    }
}

extension MediaGridViewController: NSCollectionViewDataSource, NSCollectionViewDelegate {
    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        session.items.count
    }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let item = collectionView.makeItem(withIdentifier: MediaGridItem.identifier, for: indexPath)
        guard let cell = item as? MediaGridItem, let media = session.item(at: indexPath.item) else { return item }
        cell.wall = self
        cell.largeSelectionState = collection.largeSelection?.contains(indexPath.item)
        let area = (collectionView.collectionViewLayout as? GridLayout)?.photoArea ?? 0
        cell.marqueeSelected = marqueePreview?.contains(indexPath.item)
        cell.applyMetrics(zoom, style: style,
                          photoArea: area,
                          showsFilenames: showsFilenames)
        let cachedCollage = media.isDirectory
            ? folderPreviews.cachedPreview(folder: media.url, quadrant: currentFolderQuadrant(areaOverride: area),
                                           folderModified: media.modifiedInterval)?.image
            : nil
        let held = picturesForFileChange[media.url]
        let fallback = held?.item == media ? held?.image : nil
        cell.configure(item: media, thumbnail: thumbnails.preview(at: indexPath.item, matching: media)?.image ?? fallback,
                       folderCollage: cachedCollage ?? (media.isDirectory ? fallback : nil),
                       isLive: session.photoCatalog.isLiveComponent(media))
        cell.updateTransitionVisibility(detailTransitionURL)
        // During reflow request collages only for the final visible cells in
        // requestVisibleThumbnails(), never for a provisional prepared row.
        if isActive, media.isDirectory, !isTransitioning, session.volume != .network {
            applyFolderPreview(to: cell, item: media)
        }
        return cell
    }

    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        guard isActive, !suppressSelectionCallback else { return }
        lastSelectedURL = indexPaths.map(\.item).min().flatMap { session.item(at: $0)?.url }
        session.setSelection(collection.selectionAfterInput())
    }

    func collectionView(_ collectionView: NSCollectionView, willDisplay item: NSCollectionViewItem,
                        forRepresentedObjectAt indexPath: IndexPath) {
        (item as? MediaGridItem)?.largeSelectionState = collection.largeSelection?.contains(indexPath.item)
    }

    func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
        guard isActive, !suppressSelectionCallback else { return }
        session.setSelection(collection.selectionAfterInput())
    }

    func collectionView(_ collectionView: NSCollectionView, didEndDisplaying item: NSCollectionViewItem,
                        forRepresentedObjectAt indexPath: IndexPath) {
        (item as? MediaGridItem)?.cancelDurationRequest()
    }

    // MARK: - Drag and drop

    func collectionView(_ collectionView: NSCollectionView, validateDrop draggingInfo: NSDraggingInfo,
                        proposedIndexPath: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
                        dropOperation: UnsafeMutablePointer<NSCollectionView.DropOperation>) -> NSDragOperation {
        let index = proposedIndexPath.pointee as IndexPath
        let item = dropOperation.pointee == .on && index.count > 1 ? session.item(at: index.item) : nil
        guard !fileTransition.isAnimating, !pinch.isSettling, pinch.gesture == nil else {
            collection.dropReceiver.reset(); return []
        }
        return collection.dropReceiver.validate(draggingInfo, browser: browser, over: item)
    }

    func collectionView(_ collectionView: NSCollectionView, acceptDrop draggingInfo: NSDraggingInfo,
                        indexPath: IndexPath, dropOperation: NSCollectionView.DropOperation) -> Bool {
        let item = dropOperation == .on && indexPath.count > 1 ? session.item(at: indexPath.item) : nil
        guard !fileTransition.isAnimating, !pinch.isSettling, pinch.gesture == nil else {
            collection.dropReceiver.reset(); return false
        }
        return collection.dropReceiver.accept(draggingInfo, browser: browser, over: item)
    }

    override func rightMouseDown(with event: NSEvent) {
        let point = collection.convert(event.locationInWindow, from: nil)
        // 同样只认照片本体：右键点留白不该选中旁边那张。
        let index = photoIndex(at: point)
        let clicked = index.flatMap { session.item(at: $0) }
        // Right-clicking an unselected cell selects it first, matching Finder.
        if let index, !session.selection.contains(index) {
            session.select(index: index)
        }
        guard let menu = menuProvider?(clicked) else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: collection)
    }
}

/// 格子里的照片。
///
/// `NSImageView` 只有两种缩放：整体缩进去（留白）和拉伸变形，没有"放大填满、超出裁掉"这一种。
/// 图层始终保持图片原始比例，用显式几何在完整显示和居中裁切之间过渡。
final class FillImageView: NSView {
    private let picture = CALayer()
    private weak var outgoingPicture: CALayer?
    /// 可见照片轮廓：适应时贴合原比例，填满时裁成格子；圆角和描边共用此边界。
    private let silhouette = CALayer()
    private var transitionDeadline: CFTimeInterval = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        autoresizesSubviews = false
        wantsLayer = true
        layer?.masksToBounds = true
        picture.contentsGravity = .resize
        picture.minificationFilter = .trilinear
        picture.magnificationFilter = .linear
        silhouette.masksToBounds = true
        silhouette.cornerRadius = cornerRadius
        layer?.addSublayer(silhouette)
        silhouette.addSublayer(picture)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var image: CGImage? {
        get { picture.contents.map { $0 as! CGImage } }
        set {
            CATransaction.begin(); CATransaction.setDisableActions(true)
            if image !== newValue { outgoingPicture?.removeFromSuperlayer() }
            picture.contents = newValue
            CATransaction.commit()
            updatePicture()
        }
    }

    /// The previous slot donates only its pixels. File identity, caption,
    /// hit testing and selection belong to the real cell from the first frame.
    func dissolvePicture(_ previous: CALayer) -> Bool {
        guard image != nil, let layer, !bounds.isEmpty,
              let source = previous.superlayer, source.bounds.width > 0 else { return false }
        let ratio = bounds.width / source.bounds.width
        previous.frame = previous.frame.applying(CGAffineTransform(scaleX: ratio, y: ratio))
        previous.cornerRadius = cornerRadius
        layer.addSublayer(previous)
        outgoingPicture = previous
        return true
    }

    /// true：放大填满格子、长边裁掉。false：整张照片完整显示。
    var fillsTile = false {
        didSet { if fillsTile != oldValue { updatePicture() } }
    }

    var cornerRadius: CGFloat = 6 {
        didSet {
            guard abs(cornerRadius - oldValue) > 0.05 else { return }
            let previous = silhouette.presentation()?.cornerRadius ?? silhouette.cornerRadius
            CATransaction.begin(); CATransaction.setDisableActions(true)
            silhouette.cornerRadius = cornerRadius
            CATransaction.commit()
            let duration = remainingTransition
            guard duration > 0, image != nil else {
                silhouette.removeAnimation(forKey: "cropRadius")
                return
            }
            let radius = CABasicAnimation(keyPath: "cornerRadius")
            radius.fromValue = previous
            radius.toValue = cornerRadius
            radius.duration = duration
            radius.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            silhouette.add(radius, forKey: "cropRadius")
        }
    }

    func beginTransition() { transitionDeadline = CACurrentMediaTime() + GridAnimation.duration }
    func cancelTransition() {
        transitionDeadline = 0
        outgoingPicture?.removeFromSuperlayer()
        picture.removeAllAnimations()
        silhouette.removeAllAnimations()
    }
    var presentedPictureFrame: CGRect {
        let frame = picture.presentation()?.frame ?? picture.frame
        let viewport = silhouette.presentation()?.frame ?? silhouette.frame
        return frame.offsetBy(dx: viewport.minX, dy: viewport.minY)
    }
    var presentedOutlineFrame: CGRect { silhouette.presentation()?.frame ?? silhouette.frame }
    var outlineFrame: CGRect { silhouette.frame }
    var presentedRadius: CGFloat { silhouette.presentation()?.cornerRadius ?? silhouette.cornerRadius }
    var remainingTransition: CFTimeInterval { max(0, transitionDeadline - CACurrentMediaTime()) }
    var outlineWidthForTesting: CGFloat { silhouette.borderWidth }
    var outlineColorForTesting: CGColor? { silhouette.borderColor }
    func setOutline(selected: Bool, emphasized: Bool = true, folder: Bool) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        silhouette.borderWidth = selected ? 3 : (folder ? 1 : 0)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let tint = emphasized ? NSColor.selectedContentBackgroundColor : .unemphasizedSelectedContentBackgroundColor
            silhouette.borderColor = (selected ? tint : Theme.separator).cgColor
        }
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        updatePicture()
    }

    private func updatePicture() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let target = drawnPictureFrame
        let visible = target.intersection(bounds)
        // 两层用同一时间曲线：图片保持原比例缩放，外层裁切与描边同步展开。
        // 不能只给图片圆角：填满时图片的角已在格子外，屏内四角仍会变直角。
        let duration = transitionDeadline - CACurrentMediaTime()
        move(silhouette, to: visible, duration: duration)
        move(picture, to: target.offsetBy(dx: -visible.minX, dy: -visible.minY), duration: duration)
    }

    private func move(_ targetLayer: CALayer, to target: CGRect, duration: CFTimeInterval) {
        guard targetLayer.frame != target else { return }
        guard duration > 0, image != nil else {
            if CATransaction.disableActions() {
                targetLayer.frame = target
                targetLayer.removeAnimation(forKey: "geometry")
            } else {
                CATransaction.begin(); CATransaction.setDisableActions(true)
                targetLayer.frame = target
                targetLayer.removeAnimation(forKey: "geometry")
                CATransaction.commit()
            }
            return
        }
        let previous = targetLayer.presentation()?.frame ?? targetLayer.frame
        CATransaction.begin(); CATransaction.setDisableActions(true)
        targetLayer.frame = target
        CATransaction.commit()
        guard previous.width > 0 else {
            targetLayer.removeAnimation(forKey: "geometry"); return
        }
        let position = CABasicAnimation(keyPath: "position")
        position.fromValue = CGPoint(x: previous.midX, y: previous.midY)
        position.toValue = targetLayer.position
        let size = CABasicAnimation(keyPath: "bounds")
        size.fromValue = CGRect(origin: .zero, size: previous.size)
        size.toValue = targetLayer.bounds
        let group = CAAnimationGroup()
        group.animations = [position, size]; group.duration = duration
        group.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        targetLayer.add(group, forKey: "geometry")
    }

    /// 照片在这块视图里被画到哪：填满模式下超出的部分就是被裁掉的。测试靠它验证"没有变形"。
    var drawnPictureFrame: CGRect {
        guard let image, bounds.width > 0, bounds.height > 0 else { return bounds }
        return BrowserTransitionSource.imageRect(for: image, in: bounds, fill: fillsTile)
    }
}

/// 只压暗拼贴底部，亮照片上的白色目录名也能读清；不参与格子的布局和命中判断。
private final class FolderCaptionShade: NSView {
    var cornerRadius: CGFloat = 6 { didSet { needsDisplay = true } }
    var outlineInset: CGFloat = 1 { didSet { needsDisplay = true } }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let interior = bounds.insetBy(dx: outlineInset, dy: outlineInset)
        guard interior.width > 0, interior.height > 0 else { return }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let radius = max(0, cornerRadius - outlineInset)
        NSBezierPath(roundedRect: interior, xRadius: radius, yRadius: radius).addClip()
        let band = NSRect(x: interior.minX, y: interior.minY, width: interior.width,
                          height: min(48, interior.height * 0.45))
        NSGradient(starting: .black.withAlphaComponent(0.55), ending: .clear)?.draw(in: band, angle: 90)
    }
}

/// 网格单元根视图：显式实现 ObjC `preferredLayoutAttributesFittingAttributes:` 直接原样返回
/// `GridLayout` 算好的属性，彻底阻止 AppKit 为每个可见格子创建临时 `NSISEngine` 做自适应尺寸求解；
/// 同时直接承担外观与 Retina 倍率变化通知，省去多余的中间容器视图。
private final class GridCellRootView: NSView {
    var onLayoutSubviews: (() -> Void)?
    var onAppearanceChange: (() -> Void)?
    var onBackingChange: (() -> Void)?
    weak var item: MediaGridItem?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        autoresizesSubviews = false
        setAccessibilityElement(true)
        setAccessibilityRole(.cell)
        setAccessibilityChildren([])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func isAccessibilitySelected() -> Bool { item?.isSelected == true }

    override func setAccessibilitySelected(_ selected: Bool) {
        guard let item else { return }
        _ = item.wall?.perform(.select(selected), for: item)
    }

    override func accessibilityPerformPress() -> Bool {
        guard let item else { return false }
        return item.wall?.perform(.open, for: item) == true
    }

    @objc(preferredLayoutAttributesFittingAttributes:)
    func preferredLayoutAttributesFitting(_ layoutAttributes: NSCollectionViewLayoutAttributes) -> NSCollectionViewLayoutAttributes {
        layoutAttributes
    }

    override func layout() {
        super.layout()
        onLayoutSubviews?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        onBackingChange?()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            onBackingChange?()
            onAppearanceChange?()
        }
    }
}

final class MediaGridItem: NSCollectionViewItem {
    fileprivate enum AccessibilityAction { case open, select(Bool) }
    fileprivate weak var wall: MediaGridViewController?

    override func preferredLayoutAttributesFitting(_ layoutAttributes: NSCollectionViewLayoutAttributes) -> NSCollectionViewLayoutAttributes {
        layoutAttributes
    }
    static let identifier = NSUserInterfaceItemIdentifier("MediaGridItem")
    private let thumb = FillImageView()
    private let placeholder = NSImageView()
    /// 图标下面那行字：文件自己的扩展名。没有它，一墙"其他类型"的文件长得一模一样。
    private let placeholderCaption = NSTextField(labelWithString: "")
    /// 视频右下角那枚时长胶囊，贴着照片本体的角，不是格子的角。
    private let durationBadge = VideoDurationBadge()
    private var durationToken: VideoPosterStore.InfoToken?
    private var liveBadge: LiveComponentBadge?
    private let caption = NSTextField(labelWithString: "")
    private let captionShade = FolderCaptionShade()
    /// 照片区正下方的文件名直接由轻量 `CATextLayer` 渲染：普通照片格子仅挂载 1 个子 `NSView`（`thumb`），
    /// 改宽动画期间不再触发 20 个 `NSTextField` 视觉提供器重排与 autoresizing 约束更新。
    private let fileCaptionHighlight = CALayer()
    private let fileCaptionLayer = CATextLayer()
    var visibleFileCaptionLayers: [CALayer] {
        fileCaptionLayer.isHidden ? [] : [fileCaptionHighlight, fileCaptionLayer]
    }
    private var highlightedCaptionWidth: CGFloat = 0
    private var fileCaptionText = ""
    private var fileCaptionFont = NSFont.systemFont(ofSize: 12, weight: .regular)
    /// 这一格现在指着哪个文件：晚到的拼贴不能画到已经被复用的格子上。
    private var representedItem: MediaItem?
    var representedURL: URL? { representedItem?.url }
    private var folderVersion: MediaVersion?
    private var zoomForCaptionHeight: CGFloat = 17
    private var usesDocumentIcon = false
    /// 图标按当前照片框和档位计算，常规格子和捏合预览共用同一尺寸规则。
    private var currentZoom: GridZoom = .five
    private var showsFilenameCaption = true
    /// 屏上的拼贴，留着让测试能看像素而不是看图。
    private var collageImage: CGImage?
    private var folderImage = false
    var folderRequestSize = 0

    override func loadView() {
        let cell = GridCellRootView()
        cell.item = self
        cell.wantsLayer = true
        cell.layer?.cornerRadius = 6
        cell.onLayoutSubviews = { [weak self] in
            self?.layoutCellSubviews()
        }
        cell.onAppearanceChange = { [weak self] in
            self?.updateSelectionAppearance()
            self?.updateCaptionAppearance()
        }
        cell.onBackingChange = { [weak self] in
            self?.syncBackingScale()
        }
        view = cell

        cell.addSubview(thumb)

        placeholder.imageScaling = .scaleProportionallyUpOrDown
        placeholder.isHidden = true

        placeholderCaption.alignment = .center
        placeholderCaption.textColor = NSColor.tertiaryLabelColor
        placeholderCaption.lineBreakMode = .byTruncatingMiddle
        placeholderCaption.isHidden = true

        durationBadge.isHidden = true
        captionShade.isHidden = true

        caption.font = .systemFont(ofSize: 12, weight: .medium)
        caption.textColor = Theme.primaryText
        caption.alignment = .center
        caption.lineBreakMode = .byTruncatingMiddle
        caption.isHidden = true

        fileCaptionLayer.alignmentMode = .center
        fileCaptionLayer.truncationMode = .middle
        fileCaptionLayer.isWrapped = false
        fileCaptionLayer.isHidden = true
        fileCaptionLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        fileCaptionLayer.actions = [
            "position": NSNull(),
            "bounds": NSNull(),
            "frame": NSNull(),
            "contents": NSNull(),
            "string": NSNull(),
            "font": NSNull(),
            "fontSize": NSNull(),
            "foregroundColor": NSNull(),
            "hidden": NSNull(),
            "contentsScale": NSNull()
        ]
        fileCaptionHighlight.cornerRadius = 5
        fileCaptionHighlight.actions = ["position": NSNull(), "bounds": NSNull(), "backgroundColor": NSNull()]
        cell.layer?.addSublayer(fileCaptionHighlight)
        cell.layer?.addSublayer(fileCaptionLayer)
    }

    /// 仅在确实需要显示非照片装饰视图（文件夹名、渐变遮罩、视频时长、占位图标）时才挂入视图树；
    /// 已解码的普通照片/RAW 格子只保留 `thumb` 一个子视图，把每帧视图树开销压到最低。
    private func setSubviewVisible(_ subview: NSView, visible: Bool, below sibling: NSView? = nil) {
        subview.isHidden = !visible
        if visible {
            if subview.superview !== view {
                if let sibling, sibling.superview === view {
                    view.addSubview(subview, positioned: .below, relativeTo: sibling)
                } else {
                    view.addSubview(subview)
                }
            }
        } else if subview.superview != nil {
            subview.removeFromSuperview()
        }
    }

    private func syncBackingScale() {
        let scale = view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        if abs(fileCaptionLayer.contentsScale - scale) > 0.01 {
            fileCaptionLayer.contentsScale = scale
        }
    }

    /// 纯 frame 几何排版（0 条 Auto Layout 约束）：两种比例共用顶部正方形照片区，底部留给可选文件名带。
    private func layoutCellSubviews() {
        let bounds = view.bounds
        let bottomBand: CGFloat = showsFilenameCaption ? (currentZoom.captionHeight + 4) : 0
        let thumbHeight = max(0, bounds.height - bottomBand)
        let thumbRect = NSRect(x: 0, y: bottomBand, width: bounds.width, height: thumbHeight)
        if thumb.frame != thumbRect { thumb.frame = thumbRect }

        layoutFileCaption()
        if !captionShade.isHidden, captionShade.frame != thumbRect {
            captionShade.frame = thumbRect
        }
        if !caption.isHidden {
            let h = zoomForCaptionHeight
            let bottomPad = max(3, zoomForCaptionHeight * 0.3)
            let capRect = NSRect(x: thumbRect.minX + 4, y: thumbRect.minY + bottomPad,
                                 width: max(0, thumbRect.width - 8), height: h)
            if caption.frame != capRect { caption.frame = capRect }
        }
        if let liveBadge { positionLiveBadge(liveBadge) }
        if !durationBadge.isHidden {
            let size = durationBadge.preferredSize
            let dbRect = NSRect(x: thumbRect.maxX - 8 - size.width, y: thumbRect.minY + 10,
                                width: size.width, height: size.height)
            if durationBadge.frame != dbRect { durationBadge.frame = dbRect }
        }
        if !placeholder.isHidden {
            let phRect = currentZoom.iconRect(in: thumbRect, document: usesDocumentIcon)
            if placeholder.frame != phRect { placeholder.frame = phRect }
            if !placeholderCaption.isHidden {
                let intrinsic = placeholderCaption.intrinsicContentSize
                let pcW = min(max(0, thumbRect.width - 12), ceil(intrinsic.width) + 4)
                let pcH = max(12, ceil(intrinsic.height))
                let pcRect = NSRect(x: thumbRect.midX - pcW / 2, y: phRect.minY - 6 - pcH,
                                    width: pcW, height: pcH)
                if placeholderCaption.frame != pcRect { placeholderCaption.frame = pcRect }
            }
        }
    }

    var largeSelectionState: Bool? {
        didSet { if largeSelectionState != oldValue { updateSelectionAppearance() } }
    }

    override var isSelected: Bool {
        get { largeSelectionState ?? super.isSelected }
        set {
            super.isSelected = newValue
            updateSelectionAppearance()
        }
    }

    var marqueeSelected: Bool? {
        didSet { if marqueeSelected != oldValue { updateSelectionAppearance() } }
    }
    private var drawsSelection: Bool { marqueeSelected ?? isSelected }
    private var emphasizesSelection: Bool {
        drawsSelection && (collectionView as? NavigableCollectionView)?.emphasizesSelection == true
    }

    func beginTransition() { thumb.beginTransition() }
    func dissolvePicture(_ previous: CALayer) -> Bool {
        !folderImage && !isSelected && thumb.dissolvePicture(previous)
    }
    func cancelTransition() {
        thumb.cancelTransition()
        liveBadge?.layer?.removeAnimation(forKey: "livePhotoCorner")
    }

    /// 档位、排列、窗口宽度或文件名开关变化时重新套用：同一个格子，新尺寸。
    func applyMetrics(_ zoom: GridZoom, style: GridStyle, photoArea: CGFloat, showsFilenames: Bool = true) {
        thumb.fillsTile = style == .square
        let radius = style.cornerRadius(for: zoom, photoArea: photoArea)
        thumb.cornerRadius = radius
        view.layer?.cornerRadius = radius
        captionShade.cornerRadius = radius
        currentZoom = zoom
        showsFilenameCaption = showsFilenames
        fileCaptionLayer.isHidden = fileCaptionText.isEmpty || !showsFilenameCaption
        placeholderCaption.font = .systemFont(ofSize: max(9, zoom.captionFont - 1), weight: .semibold)
        durationBadge.fontSize = max(10, zoom.captionFont)
        caption.font = .systemFont(ofSize: zoom.captionFont + 1, weight: .semibold)
        zoomForCaptionHeight = zoom.captionHeight
        syncBackingScale()
        updateCaptionAppearance()
        updateFileCaptionAppearance()
        updateFolderOutline()
        layoutCellSubviews()
    }

    /// 仅可用宽度变化（列数、排列比例、文件名显示状态不变）时的轻量更新：
    /// 不重设字体（避免逐帧作废文字固有尺寸），只同步圆角与子视图 frame。
    func applyPhotoArea(_ photoArea: CGFloat, zoom: GridZoom, style: GridStyle) {
        let radius = style.cornerRadius(for: zoom, photoArea: photoArea)
        thumb.cornerRadius = radius
        if let layer = view.layer, abs(layer.cornerRadius - radius) > 0.05 {
            layer.cornerRadius = radius
        }
        if !captionShade.isHidden, abs(captionShade.cornerRadius - radius) > 0.05 {
            captionShade.cornerRadius = radius
        }
        layoutCellSubviews()
    }

    func setLiveBadge(_ visible: Bool) {
        guard visible != (liveBadge != nil) else { return }
        if visible {
            let badge = LiveComponentBadge(side: 20)
            liveBadge = badge
            view.addSubview(badge)
            positionLiveBadge(badge)
        } else {
            liveBadge?.removeFromSuperview()
            liveBadge = nil
        }
    }

    private func positionLiveBadge(_ badge: LiveComponentBadge) {
        // 取图片与裁切窗口的交集，不能把上下或左右的留白算进照片。
        guard thumb.image != nil, !thumb.bounds.isEmpty else { badge.isHidden = true; return }
        let visible = thumb.drawnPictureFrame.intersection(thumb.bounds)
        let frame = view.convert(visible, from: thumb)
        let placement = LiveComponentBadge.placement(in: frame, side: badge.frame.width)
        let wasVisible = !badge.isHidden && badge.frame.origin != .zero
        badge.isHidden = placement == nil
        guard let origin = placement?.origin else { return }
        guard badge.frame.origin != origin else { return }
        let layer = badge.layer
        let previous = layer?.presentation()?.position ?? layer?.position
        badge.setFrameOrigin(origin)
        let duration = thumb.remainingTransition
        guard wasVisible, duration > 0, let layer, let previous else {
            layer?.removeAnimation(forKey: "livePhotoCorner")
            return
        }
        // 和轮廓共用动画截止时间与曲线，快速反向切换从当前显示位置接续。
        let motion = CABasicAnimation(keyPath: "position")
        motion.fromValue = previous
        motion.toValue = layer.position
        motion.duration = duration
        motion.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(motion, forKey: "livePhotoCorner")
    }

    func configure(item: MediaItem, thumbnail: CGImage?, folderCollage: CGImage? = nil, isLive: Bool = false) {
        // 格子会被复用：上一个文件的拼贴只能留在"还是同一个文件夹"的时候，换了 URL 必须清掉。
        // 之前只在照片格子上清，于是换目录后文件夹格子还挂着上一个目录的拼贴。
        let nextFolderVersion = item.isDirectory ? item.version : nil
        if representedURL != item.url || folderVersion != nextFolderVersion {
            cancelTransition()
            forgetFolderPreview()
            // 文件名用 CATextLayer 绘制，VoiceOver 无法从像素和图层中获取它。
            view.setAccessibilityLabel(item.name)
            view.setAccessibilityRoleDescription(item.isDirectory ? L("文件夹") : item.kind.localizedName)
        }
        folderVersion = nextFolderVersion
        representedItem = item
        setLiveBadge(isLive)
        usesDocumentIcon = MediaIcon.prefersDocumentIcon(for: item)
        // 目录在拼贴/图标底部显示覆盖标题；文件按「显示文件名」开关在照片区下方展示文件名。
        caption.stringValue = item.isDirectory ? item.name : ""
        setSubviewVisible(caption, visible: item.isDirectory)
        let nextFileCaption = item.isDirectory ? "" : item.name
        if fileCaptionText != nextFileCaption {
            fileCaptionText = nextFileCaption
            fileCaptionLayer.string = nextFileCaption
        }
        fileCaptionLayer.isHidden = item.isDirectory || !showsFilenameCaption
        syncBackingScale()
        updateFileCaptionAppearance()
        view.toolTip = item.name
        updateDurationBadge(for: item)

        if !item.isDirectory {
            // 照片就是它自己：复用到这一格的文件夹拼贴不能留下来。
            collageImage = nil
            folderImage = false
            if let thumbnail {
                show(thumbnail)
            } else {
                showPlaceholder(for: item)
            }
        } else if let collage = folderCollage ?? collageImage {
            // 文件夹直接拿已缓存的拼贴上屏（不先挂载占位图标再拆掉），滚动时零闪烁零多余排版。
            collageImage = collage
            folderImage = true
            show(collage)
        } else {
            showPlaceholder(for: item)
        }
        updateFolderOutline()
        updateCaptionAppearance()
        layoutCellSubviews()
    }

    fileprivate func cancelDurationRequest() { durationToken = nil }

    /// A displayed collage or poster can outlive its entry in the cache.
    /// Only lend it to a pinch or file drag for the same file version.
    func displayedContent(for item: MediaItem) -> (image: CGImage?, duration: String?)? {
        guard representedItem == item else { return nil }
        return (thumb.image, durationBadge.isHidden ? nil : durationBadge.text)
    }

    fileprivate func updateTransitionVisibility(_ url: URL?) {
        let alpha: CGFloat = url != nil && representedURL == url ? 0 : 1
        if view.alphaValue != alpha { view.alphaValue = alpha }
    }

    /// 路径变了、格子被复用了：晚到的时长不能画到别的文件上。
    fileprivate func resumeDurationIfNeeded() {
        if let item = representedItem, item.kind == .video, durationToken == nil, durationBadge.isHidden {
            updateDurationBadge(for: item)
        }
    }

    private func updateDurationBadge(for item: MediaItem) {
        cancelDurationRequest()
        guard item.kind == .video, item.isNativelyPlayableVideo else {
            setSubviewVisible(durationBadge, visible: false)
            return
        }
        let stamp = item.version
        if let info = VideoPosterStore.shared.cachedInfo(for: item.url, stamp: stamp), info.hasDuration {
            durationBadge.text = info.durationText
            setSubviewVisible(durationBadge, visible: true)
            return
        }
        setSubviewVisible(durationBadge, visible: false)
        guard wall?.isActive != false else { return }
        let token = VideoPosterStore.InfoToken()
        durationToken = token
        VideoPosterStore.shared.info(for: item.url, stamp: stamp, token: token) { [weak self] info in
            guard let self, self.representedURL == item.url,
                  let info, info.hasDuration else { return }
            self.durationBadge.text = info.durationText
            self.setSubviewVisible(self.durationBadge, visible: true)
            self.layoutCellSubviews()
        }
    }

    fileprivate func forgetFolderPreview() {
        folderVersion = nil
        collageImage = nil
        folderImage = false
        folderRequestSize = 0
    }

    /// 这个文件夹的拼贴到了。格子已经换了别的文件就忽略。
    func applyFolderPreview(_ image: CGImage?) {
        guard let image else { return }
        collageImage = image
        folderImage = true
        show(image)
        updateFolderOutline()
        updateCaptionAppearance()
        layoutCellSubviews()
    }

    private func updateCaptionAppearance() {
        let overlaysPhoto = folderImage && !caption.isHidden
        caption.textColor = overlaysPhoto ? .white : (emphasizesSelection ? Theme.accent : Theme.primaryText)
        setSubviewVisible(captionShade, visible: overlaysPhoto, below: caption)
        if !caption.isHidden {
            caption.wantsLayer = true
            // 用局部渐变提供对比度，不给浅色背景上的文字加一圈脏阴影。
            caption.layer?.shadowOpacity = 0
        }
    }

    private func show(_ image: CGImage) {
        thumb.image = image
        thumb.isHidden = false
        placeholder.image = nil
        setSubviewVisible(placeholder, visible: false)
        setSubviewVisible(placeholderCaption, visible: false)
    }

    /// 没有画面可画时的这一格：媒体类型给 SF Symbol，其他文件给系统的类型图标 + 扩展名。
    private func showPlaceholder(for item: MediaItem) {
        thumb.image = nil
        thumb.isHidden = false
        setSubviewVisible(placeholder, visible: true)
        let icon = MediaIcon.gridIcon(for: item)
        placeholder.image = icon.image
        placeholder.contentTintColor = icon.tint
        let badge = MediaIcon.badgeText(for: item)
        placeholderCaption.stringValue = badge ?? ""
        setSubviewVisible(placeholderCaption, visible: badge != nil)
    }

    /// 目录格子给拼贴描一条发丝线：四张图直接拼在一起会读成一张怪照片。
    private func updateFolderOutline() {
        thumb.setOutline(selected: drawsSelection, emphasized: emphasizesSelection, folder: folderImage)
    }

    private func updateSelectionAppearance() {
        captionShade.outlineInset = drawsSelection ? 3 : 1
        updateFolderOutline()
        if !caption.isHidden { updateCaptionAppearance() }
        updateFileCaptionAppearance()
    }

    fileprivate func refreshSelectionColors() {
        if drawsSelection { updateSelectionAppearance() }
    }

    private func updateFileCaptionAppearance() {
        let weight: NSFont.Weight = drawsSelection ? .medium : .regular
        let size = currentZoom.captionFont
        let nextFont = NSFont.systemFont(ofSize: size, weight: weight)
        fileCaptionFont = nextFont
        fileCaptionLayer.font = nextFont as CTFont
        fileCaptionLayer.fontSize = size
        let highlighted = drawsSelection && !fileCaptionLayer.isHidden
        let focused = emphasizesSelection
        let color: NSColor = focused ? .alternateSelectedControlTextColor : (drawsSelection ? Theme.primaryText : .secondaryLabelColor)
        let background: NSColor = focused ? .selectedContentBackgroundColor : .unemphasizedSelectedContentBackgroundColor
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            fileCaptionLayer.foregroundColor = color.cgColor
            fileCaptionHighlight.backgroundColor = highlighted ? background.cgColor : nil
        }
        highlightedCaptionWidth = highlighted ? ceil((fileCaptionText as NSString).size(withAttributes: [.font: nextFont]).width) + 8 : 0
        layoutFileCaption()
    }

    /// 底色只占用原有的文件名带。长文件名两边留白，仍从中间截断。
    private func layoutFileCaption() {
        guard !fileCaptionLayer.isHidden else { return }
        let h = currentZoom.captionHeight
        let lineH = min(h, ceil(fileCaptionFont.ascender - fileCaptionFont.descender + max(0, fileCaptionFont.leading)) + 1)
        let width = max(0, view.bounds.width - 4)
        let inset: CGFloat = highlightedCaptionWidth > 0 ? min(4, width / 2) : 0
        let textFrame = CGRect(x: 2 + inset, y: floor((h - lineH) * 0.5),
                               width: width - 2 * inset, height: lineH)
        if fileCaptionLayer.frame != textFrame { fileCaptionLayer.frame = textFrame }
        if highlightedCaptionWidth > 0 {
            let w = min(width, highlightedCaptionWidth)
            fileCaptionHighlight.frame = CGRect(x: textFrame.midX - w / 2, y: 0, width: w, height: h)
        }
    }

    /// 点（格子坐标系）是否落在照片本体或正下方的文件名文字上。
    /// 没有图时轮廓等于整个照片区，所以占位、视频和拼贴仍然整格可点。
    func containsPhoto(atCellPoint point: NSPoint) -> Bool {
        if !fileCaptionLayer.isHidden, !fileCaptionText.isEmpty {
            let h = currentZoom.captionHeight
            let bottomBand: CGFloat = showsFilenameCaption ? (h + 4) : 0
            let bandRect = NSRect(x: 2, y: max(0, bottomBand - 4 - h),
                                  width: max(0, view.bounds.width - 4), height: h)
            if bandRect.contains(point) {
                let measured = ceil((fileCaptionText as NSString).size(withAttributes: [.font: fileCaptionFont]).width)
                let textWidth = min(bandRect.width, measured + 8)
                let textRect = NSRect(x: bandRect.midX - textWidth / 2,
                                      y: bandRect.minY,
                                      width: textWidth,
                                      height: bandRect.height)
                if textRect.contains(point) { return true }
            }
        }
        let frame = thumb.outlineFrame
        guard !frame.isEmpty else { return thumb.bounds.contains(thumb.convert(point, from: view)) }
        return frame.contains(thumb.convert(point, from: view))
    }

    /// 照片轮廓在集合视图坐标里的位置：框选用它，和点击命中同一条边界。
    ///
    /// 目标坐标必须是**集合视图**这一层。`view` 是格子自己，用 `view.convert` 转出来的还是
    /// 格子内坐标——每一格都是从自己左上角量起的 0…格子边长，于是整面墙的格子全都叠在原点附近。
    /// 框选的矩形在集合视图坐标里，两边不是同一套坐标时：从左上角一拖，矩形正好压在所有格子的
    /// 格子内坐标上，整屏全中；从下半屏一拖，又谁都压不着，怎么拖都没反应（用户 2026-09-15 报的
    /// 就是这个：左上角滑一下全选，别处滑都无效）。轮廓还没量出来时整格算照片，和点击同一条规则。
    var photoFrameInCollection: CGRect {
        let space = collectionView ?? view
        guard !thumb.outlineFrame.isEmpty else { return space.convert(view.bounds, from: view) }
        return space.convert(thumb.outlineFrame, from: thumb)
    }

    var photoBounds: CGRect { thumb.frame }

    /// A just-recycled layer may not yet share the window's render tree.
    /// Convert via NSView for layout, applying both live transforms explicitly.
    func displayedPhotoArea(in host: NSView) -> CGRect? {
        guard let collectionView, !thumb.frame.isEmpty else { return nil }
        func rendered(_ rect: CGRect, in view: NSView) -> CGRect {
            guard let layer = view.layer else { return rect }
            let x = layer.bounds.minX + layer.bounds.width * layer.anchorPoint.x
            let y = layer.bounds.minY + layer.bounds.height * layer.anchorPoint.y
            return rect.offsetBy(dx: -x, dy: -y).applying(CATransform3DGetAffineTransform(layer.sublayerTransform))
                .offsetBy(dx: x, dy: y)
        }
        let photo = view.convert(rendered(thumb.frame, in: view), to: collectionView)
        return collectionView.convert(rendered(photo, in: collectionView), to: host)
    }

    func containsDisplayedPhoto(at point: CGPoint) -> Bool {
        guard let collectionView, let box = displayedPhotoArea(in: view), box.width > 0 else { return false }
        let local = view.convert(point, from: collectionView)
        let scale = thumb.frame.width / box.width
        let unscaled = CGPoint(x: thumb.frame.minX + (local.x - box.minX) * scale,
                               y: thumb.frame.minY + (local.y - box.minY) * scale)
        return containsPhoto(atCellPoint: unscaled)
    }

    func transitionSource(in container: NSView, fallback: CGImage?) -> BrowserTransitionSource? {
        guard !thumb.bounds.isEmpty, let image = thumb.image ?? fallback else { return nil }
        let imageFrame: CGRect
        let frame: CGRect
        if thumb.image != nil, thumb.remainingTransition > 0 {
            // A double-click during the fit/square animation starts at the visible crop.
            imageFrame = thumb.presentedPictureFrame
            frame = thumb.presentedOutlineFrame
        } else {
            imageFrame = BrowserTransitionSource.imageRect(for: image, in: thumb.bounds, fill: thumb.fillsTile)
            frame = imageFrame.intersection(thumb.bounds)
        }
        let base = thumb.convert(thumb.bounds, to: container)
        let shown = wall?.pinch.isSettling == true ? displayedPhotoArea(in: container) ?? base : base
        let scale = base.width > 0 ? shown.width / base.width : 1
        func place(_ rect: CGRect) -> CGRect {
            let original = thumb.convert(rect, to: container)
            return CGRect(x: shown.minX + (original.minX - base.minX) * scale,
                          y: shown.minY + (original.minY - base.minY) * scale,
                          width: original.width * scale, height: original.height * scale)
        }
        return BrowserTransitionSource(image: image, frame: place(frame), imageFrame: place(imageFrame),
                                       cornerRadius: thumb.cornerRadius * scale)
    }

    // MARK: - 测试钩子
    var selectionBorderWidthForTesting: CGFloat { thumb.outlineWidthForTesting }
    var selectionBorderColorForTesting: CGColor? { thumb.outlineColorForTesting }
    var fileCaptionColorForTesting: CGColor? { fileCaptionLayer.foregroundColor }
    var fileCaptionBackgroundForTesting: CGColor? { fileCaptionHighlight.backgroundColor }
    var fileCaptionBackgroundFrameForTesting: CGRect { fileCaptionHighlight.frame }
    /// 时长胶囊在这一格坐标系里的位置；没有时长时是 nil。
    var durationBadgeFrameForTesting: CGRect? { durationBadge.isHidden ? nil : durationBadge.frame }
    /// 时长文字，空字符串表示没显示。
    var durationTextForTesting: String { durationBadge.isHidden ? "" : durationBadge.text }
    var drawnPictureFrameForTesting: CGRect { thumb.drawnPictureFrame }
    var isCroppingForTesting: Bool { thumb.remainingTransition > 0 }
    var presentedRadiusForTesting: CGFloat { thumb.presentedRadius }
    var thumbFrameForTesting: CGRect { thumb.frame }
    var folderPreviewImage: CGImage? { folderImage ? collageImage : nil }
    var folderCaptionColorForTesting: NSColor? { caption.textColor }
    var folderCaptionShadeVisibleForTesting: Bool { !captionShade.isHidden }
    var fileCaptionTextForTesting: String { fileCaptionLayer.isHidden ? "" : fileCaptionText }
}

/// 排列方式：整张显示，还是裁成正方形。
///
/// 它**不参与排版**：两种排列的列数、列宽、位置、缝完全一样，格子也永远是一行几张那么大。
/// 它只决定照片在自己格子里怎么画——居中留白，还是撑满并裁掉长边。
enum GridStyle: Int, CaseIterable {
    case fit, square

    var title: String {
        switch self {
        case .fit: return L("适应")
        case .square: return L("正方形")
        }
    }

    var symbol: String {
        switch self {
        case .fit: return "rectangle"
        case .square: return "square"
        }
    }

    func cornerRadius(for zoom: GridZoom, photoArea: CGFloat) -> CGFloat {
        switch self {
        case .fit: return zoom.cornerRadius(photoArea: photoArea)
        case .square: return min(6, max(2, photoArea * 0.02))
        }
    }
}

/// 缩略图墙的档位：**一行几张**。
///
/// 这是唯一需要用户决定的量：窗口再宽再窄，一行都是这么多张，照片大小由窗口宽度算出来。
/// 苹果相册就是这个语义。
enum GridZoom: Int, CaseIterable {
    case nine, seven, five, three

    /// Includes the gaps at both outer edges as well as between photos.
    func photoArea(in width: CGFloat) -> CGFloat {
        max(1, (width - CGFloat(columns + 1) * gap) / CGFloat(columns))
    }

    /// 一行几张。
    var columns: Int {
        switch self {
        case .three: return 3
        case .five: return 5
        case .seven: return 7
        case .nine: return 9
        }
    }

    var title: String {
        switch self {
        case .three: return L("3 张")
        case .five: return L("5 张")
        case .seven: return L("7 张")
        case .nine: return L("9 张")
        }
    }

    /// 两格之间的缝。只跟档位走，不跟排列方式走——缝属于排版，换排列方式不改排版。
    var gap: CGFloat {
        switch self {
        case .three: return 16
        case .five: return 14
        case .seven: return 12
        case .nine: return 10
        }
    }

    /// 名字那一行的高度。
    var captionHeight: CGFloat {
        switch self {
        case .three, .five: return 18
        case .seven, .nine: return 15
        }
    }

    var captionFont: CGFloat {
        switch self {
        case .three, .five: return 12
        case .seven: return 11
        case .nine: return 10
        }
    }

    /// 圆角随照片大小走：3 张一行的照片要大圆角，9 张一行的小圆角。
    func cornerRadius(photoArea: CGFloat) -> CGFloat {
        min(12, max(4, photoArea * 0.045))
    }

    func symbolSide(photoArea: CGFloat) -> CGFloat {
        max(18, photoArea * 0.34)
    }

    /// 系统文档图标（PDF、压缩包、脚本…）的边长。它比 SF Symbol 细，给大一点才认得出是什么。
    func documentIconSide(photoArea: CGFloat) -> CGFloat {
        max(24, photoArea * 0.44)
    }

    func iconRect(in box: CGRect, document: Bool) -> CGRect {
        let side = document ? documentIconSide(photoArea: box.width) : symbolSide(photoArea: box.width)
        let height = document ? side : side * 0.86
        return CGRect(x: box.midX - side / 2, y: box.midY - height / 2, width: side, height: height)
    }
}

/// 视频格子右下角那枚「▶ 8:42」胶囊。
///
/// 视频以前是一个居中的大播放图标——格子里没有任何一帧画面，一墙视频就是一片同样的图标。
/// 现在格子画的是真实的一帧，长度单独标在角上：白色小三角 + 时长，压在照片上，不抢画面。
///
/// 它自己画，不放子视图：格子尺寸由布局算出来，装饰自己再带一套自适应约束只会和格子的
/// frame 打架（实测会打出约束冲突日志）。位置由格子给（`frame`），尺寸由 `preferredSize` 给。
final class VideoDurationBadge: NSView {
    var text: String = "" {
        didSet { invalidateIntrinsicContentSize(); needsDisplay = true }
    }

    var fontSize: CGFloat = 11 {
        didSet {
            guard abs(fontSize - oldValue) > 0.01 else { return }
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    override var intrinsicContentSize: NSSize { preferredSize }

    private var drawing: VideoDurationDrawing { VideoDurationDrawing(text: text, fontSize: fontSize) }
    var preferredSize: NSSize { drawing.preferredSize }
    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        drawing.draw(in: bounds)
    }
}

/// Shared by the native cell and the transient zoom layers. No media reads.
struct VideoDurationDrawing {
    let text: String
    let fontSize: CGFloat

    private var attributes: [NSAttributedString.Key: Any] {
        [.font: NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .semibold),
         .foregroundColor: NSColor.white]
    }

    /// 三角 + 时长 + 内边距，格子用它决定 frame。
    var preferredSize: NSSize {
        let width = (text as NSString).size(withAttributes: attributes).width
        return NSSize(width: ceil(width) + 24, height: ceil(fontSize) + 7)
    }

    func draw(in bounds: CGRect) {
        guard !text.isEmpty else { return }
        NSColor.black.withAlphaComponent(0.62).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()

        let triangle = NSBezierPath()
        let center = NSPoint(x: bounds.minX + 10, y: bounds.midY)
        triangle.move(to: NSPoint(x: center.x - 3, y: center.y - 4.5))
        triangle.line(to: NSPoint(x: center.x + 4.5, y: center.y))
        triangle.line(to: NSPoint(x: center.x - 3, y: center.y + 4.5))
        triangle.close()
        NSColor.white.setFill()
        triangle.fill()

        let size = (text as NSString).size(withAttributes: attributes)
        (text as NSString).draw(at: NSPoint(x: bounds.maxX - size.width - 6,
                                            y: bounds.midY - size.height / 2),
                                withAttributes: attributes)
    }
}

/// 网格切换的动画参数，只此一份。
enum GridAnimation {
    static let pinchDissolve: CFTimeInterval = 0.115
    /// 适应 ↔ 正方形格子内裁切过渡时长。
    static let duration: CFTimeInterval = 0.24
    /// 缩略图墙 − / + 列数档位原地淡入淡出时长（对齐苹果相册）。
    static let zoomDuration: CFTimeInterval = 0.20
}


/// A file drag is independent of NSCollectionView's internal item reordering.
/// The collection remains a destination for drops onto folders.
private final class GridFileDragSource: NSObject, NSDraggingSource, MediaDragOrigin {
    var draggedMedia: [MediaItem] = []

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        draggedMedia.removeAll()
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        if context != .withinApplication, draggedMedia.contains(where: { $0.url.isSSHLibrary && $0.isDirectory }) { return [] }
        return context == .withinApplication ? [.copy, .move] : .copy
    }
}

/// Hit testing belongs to the collection, so both the icon and caption open the same item.
final class NavigableCollectionView: NSCollectionView {
    /// AppKit otherwise builds and releases a bridged NSIndexPath per file
    /// on every selection refresh. Keep the keyboard anchor native, expose
    /// the full group on demand and bind each actual cell as it appears.
    fileprivate var largeSelection: IndexSet?
    private var extendingGroup: IndexSet?

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.shift), (123...126).contains(event.keyCode) {
            extendingGroup = largeSelection
        }
        defer { extendingGroup = nil }
        super.keyDown(with: event)
    }

    fileprivate func selectionAfterInput() -> IndexSet {
        var rows = IndexSet(super.selectionIndexPaths.map(\.item))
        if let extendingGroup {
            // AppKit extends its navigation anchor. The rest of a compact
            // selection must survive even when that anchor moves offscreen.
            rows.formUnion(extendingGroup)
            largeSelection = rows
        } else {
            largeSelection = nil
        }
        return rows
    }

    func restoreSelection(_ indexes: IndexSet) {
        let large = indexes.count > 4096
        let native = large ? indexes.first.map { IndexSet(integer: $0) } ?? [] : indexes
        let paths = Set(native.map { IndexPath(item: $0, section: 0) })
        largeSelection = nil
        if super.selectionIndexPaths != paths { super.selectionIndexPaths = paths }
        largeSelection = large ? indexes : nil
    }

    override var selectionIndexPaths: Set<IndexPath> {
        get {
            guard let largeSelection else { return super.selectionIndexPaths }
            return Set(largeSelection.map { IndexPath(item: $0, section: 0) })
        }
        set { largeSelection = nil; super.selectionIndexPaths = newValue }
    }

    override var selectionIndexes: IndexSet {
        get { largeSelection ?? super.selectionIndexes }
        set { largeSelection = nil; super.selectionIndexes = newValue }
    }

    // CALayer stores resolved colors. Refresh only visible selections when
    // focus, key window or the system accent changes.
    private var hasSelectionFocus = false
    var emphasizesSelection: Bool { hasSelectionFocus && window?.isKeyWindow == true }

    fileprivate func refreshSelectionColors() {
        for case let item as MediaGridItem in visibleItems() { item.refreshSelectionColors() }
    }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        hasSelectionFocus = true
        refreshSelectionColors()
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        cancelMarquee()
        hasSelectionFocus = false
        refreshSelectionColors()
        return true
    }

    var onOpen: ((Int) -> Void)?
    var onSingleClick: ((Int) -> Void)?
    var onCancelMarquee: (() -> Void)?
    let dropReceiver = MediaDropReceiver()
    override func draggingExited(_ sender: NSDraggingInfo?) {
        dropReceiver.reset()
        super.draggingExited(sender)
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        dropReceiver.reset()
        super.draggingEnded(sender)
    }

    typealias DragPayload = (items: [NSDraggingItem], originals: [MediaItem])
    var dragItems: ((Int, NSPoint) -> DragPayload?)?
    private var pressedItem: (index: Int, origin: NSPoint)?
    private let fileDragSource = GridFileDragSource()
    var startFileDrag: (NSView, [NSDraggingItem], NSEvent, NSDraggingSource) -> Void = { view, items, event, source in
        let drag = view.beginDraggingSession(with: items, event: event, source: source)
        drag.animatesToStartingPositionsOnCancelOrFail = false
        drag.draggingFormation = .none
    }
    /// 点（集合视图坐标）落在哪张照片本体上；空白返回 nil，交给 `onEmptyClick`。
    var photoHitTest: ((NSPoint) -> Int?)?
    var zoomIsSettling: (() -> Bool)?
    /// 带 shift / command 的点击：区间与增减由控制器处理，返回 true 表示已消费这次点击。
    var onClick: ((Int, NSEvent.ModifierFlags) -> Bool)?
    /// 点在照片之外：格子的留白或真正的空白。
    var onEmptyClick: (() -> Void)?
    enum MarqueePhase { case preview, commit }
    var onMarqueeSelect: ((CGRect, NSEvent.ModifierFlags, MarqueePhase) -> Void)?

    /// 拖出这个距离才算框选，否则当成点了一下空白。
    private let marqueeThreshold: CGFloat = 3
    private var marqueeOrigin: NSPoint?
    private var marqueePointer: NSPoint?
    private var marqueeFlags: NSEvent.ModifierFlags = []
    private let edgeScroll = SelectionAutoscroll()
    private var marqueeLayer: CAShapeLayer?
    var isTrackingGesture: Bool { marqueeOrigin != nil || pressedItem != nil }
    let fileTransition = GridFileTransition()
    private var motionClick: (index: Int?, point: NSPoint)?
    fileprivate func clearMotionClick() { motionClick = nil }

    override func mouseDown(with event: NSEvent) {
        let prior = motionClick
        cancelMarquee()
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        // 第一击后照片仍在滑动。系统判定的原处双击属于第一击那张，
        // 第一击点到正在淡出的旧图时也不能打开随后补到这里的另一张。
        if event.clickCount == 2, let prior, hypot(prior.point.x - point.x, prior.point.y - point.y) <= 5 {
            if let index = prior.index { onOpen?(index) }
            return
        }
        let hit = photoHitTest?(point)
        if event.clickCount == 1, fileTransition.isAnimating || zoomIsSettling?() == true,
           event.modifierFlags.intersection([.shift, .command, .control, .option]).isEmpty {
            motionClick = (hit, point)
        }
        guard let index = hit else {
            // 留白：先记下起点，是「点一下」还是「框选」等 mouseUp 说了算。
            marqueeOrigin = point
            marqueeFlags = event.modifierFlags
            return
        }
        if event.clickCount == 2 {
            onOpen?(index)
            return
        }
        if onClick?(index, event.modifierFlags) == true { return }
        pressedItem = (index, event.locationInWindow)
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let pressedItem {
            let location = event.locationInWindow
            guard hypot(location.x - pressedItem.origin.x, location.y - pressedItem.origin.y) >= marqueeThreshold else { return }
            clearMotionClick()
            // A system drag may consume mouseUp. End our press *before* handing
            // over control; the next mouseDown always performs a fresh hit test.
            self.pressedItem = nil
            guard let payload = dragItems?(pressedItem.index, point), !payload.items.isEmpty else { return }
            fileDragSource.draggedMedia = payload.originals
            startFileDrag(self, payload.items, event, fileDragSource)
            return
        }
        guard let origin = marqueeOrigin else { return }
        guard marqueePointer != nil || isMarquee(marqueeRect(from: origin, to: point)) else { return }
        clearMotionClick()
        marqueePointer = event.locationInWindow
        refreshMarquee()
        edgeScroll.update(view: self, pointer: event.locationInWindow, maximumSpeed: 1800)
    }

    override func mouseUp(with event: NSEvent) {
        if let pressedItem {
            self.pressedItem = nil
            onSingleClick?(pressedItem.index)
            return
        }
        guard let origin = marqueeOrigin else { return }
        let rect = marqueeRect(from: origin, to: convert(event.locationInWindow, from: nil))
        let dragged = marqueePointer != nil || isMarquee(rect)
        removeMarquee()
        guard dragged else {
            onEmptyClick?()             // 只是点了一下空白：取消选择
            return
        }
        onMarqueeSelect?(rect, marqueeFlags, .commit)
    }

    private var marqueeViewport: CGRect {
        guard let scroll = enclosingScrollView else { return visibleRect }
        return BrowserTransitionSource.viewport(of: scroll, in: self)
    }

    /// 鼠标停在窗口边缘也要持续滚动。指针保留窗口坐标，起点保留文档坐标。
    fileprivate func refreshMarquee() {
        guard let origin = marqueeOrigin, let pointer = marqueePointer else { return }
        layoutSubtreeIfNeeded()
        let rect = marqueeRect(from: origin, to: convert(pointer, from: nil))
        let visible = marqueeViewport.insetBy(dx: -2, dy: -2)
        let clipped = rect.intersection(visible)
        showMarquee(clipped.isNull ? .zero : clipped)
        onMarqueeSelect?(rect, marqueeFlags, .preview)
    }

    private func isMarquee(_ rect: CGRect) -> Bool {
        rect.width >= marqueeThreshold || rect.height >= marqueeThreshold
    }

    func cancelMarquee() {
        clearMotionClick()
        pressedItem = nil
        if marqueeOrigin != nil { onCancelMarquee?() }
        removeMarquee()
    }

    override func cancelOperation(_ sender: Any?) {
        if isTrackingGesture { cancelMarquee() } else { super.cancelOperation(sender) }
    }

    private func removeMarquee() {
        edgeScroll.stop()
        marqueePointer = nil
        marqueeOrigin = nil
        marqueeLayer?.removeFromSuperlayer()
        marqueeLayer = nil
    }

    private func marqueeRect(from origin: NSPoint, to point: NSPoint) -> CGRect {
        // 远离窗口的距离只影响滚动速度，不提前选中视口以外尚未经过的行。
        let visible = marqueeViewport
        let y = min(max(point.y, visible.minY), visible.maxY)
        return CGRect(x: min(origin.x, point.x), y: min(origin.y, y),
                      width: abs(point.x - origin.x), height: abs(y - origin.y))
    }

    private func showMarquee(_ rect: CGRect) {
        let layer: CAShapeLayer
        if let marqueeLayer {
            layer = marqueeLayer
        } else {
            wantsLayer = true
            layer = CAShapeLayer()
            layer.fillColor = NSColor.controlAccentColor.withAlphaComponent(0.15).cgColor
            layer.strokeColor = NSColor.controlAccentColor.cgColor
            layer.lineWidth = 1
            // AppKit 在滚动中不断把新格子的图层加到最后，选框始终在照片上方。
            layer.zPosition = 3
            self.layer?.addSublayer(layer)
            marqueeLayer = layer
        }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        layer.path = CGPath(rect: rect, transform: nil)
        CATransaction.commit()
    }

}
