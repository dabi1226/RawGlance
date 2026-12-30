import AppKit
import SwiftUI
import PhotoBrowserCore

/// 主窗口：统一拦截多键鼠标侧键（`buttonNumber == 3` 后退 / `buttonNumber == 4` 前进），
/// 让光标停在照片墙、列表、大图、侧边栏或信息栏任意位置时按侧键都能直接返回/前进。
private final class BrowserWindow: NSWindow {
    var onSideButtonNavigate: ((Int) -> Void)?
    var routeInput: ((NSEvent) -> Bool)?
    var onQuickLook: ((NSEvent) -> Bool)?

    // AppKit sends this request via the responder chain, outside sendEvent.
    override func quickLook(with event: NSEvent) {
        if onQuickLook?(event) != true { super.quickLook(with: event) }
    }

    override func sendEvent(_ event: NSEvent) {
        if attachedSheet == nil {
            if routeInput?(event) == true { return }
            switch event.type {
            case .otherMouseDown:
                if event.buttonNumber == 3 {
                    onSideButtonNavigate?(-1)
                    return
                }
                if event.buttonNumber == 4 {
                    onSideButtonNavigate?(1)
                    return
                }
            case .otherMouseUp, .otherMouseDragged:
                if event.buttonNumber == 3 || event.buttonNumber == 4 {
                    return
                }
            default:
                break
            }
        }
        super.sendEvent(event)
    }
}

/// A transient message may overlap the bottom edge of the player. It must
/// never intercept a press intended for a playback control or the canvas.
private final class BrowserStatusBar: NSView {
    var overlaysMedia = false
    override func hitTest(_ point: NSPoint) -> NSView? {
        overlaysMedia ? nil : super.hitTest(point)
    }
}

/// A directory browser and a temporary detail presentation in the same window.
final class BrowserController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    let session: BrowserSession
    var canvas: ImageCanvas { singleController.canvas }
    var pipeline: PreviewPipeline { singleController.previewPipeline }
    let inspector = InspectorView(frame: .zero)
    let sidebar = SidebarView()

    let listController: MediaListViewController
    let gridController: MediaGridViewController
    private let singleController: SinglePhotoViewController
    private let contentHost = NSView()
    /// The content column: the active mode's view above the status bar. The status bar spans the
    /// content area only, which is where Finder puts it too.
    private let contentColumn = AppearanceAwareView()
    private let statusLabel = Theme.label("", size: 11, color: NSColor.secondaryLabelColor)
    private let statsLabel = Theme.label("", size: 11, color: NSColor.secondaryLabelColor)
    /// What is selected, in every mode.
    private let selectionLabel = Theme.label("", size: 11, color: NSColor.secondaryLabelColor)
    private let spinner = NSProgressIndicator()
    private let rightStatusStack = NSStackView()
    private let statusBar = BrowserStatusBar()
    private let detailStatusBackground = AppearanceAwareView()
    private let statusSeparator = Theme.separatorLine()
    private lazy var browsingToolbar = buildToolbar(detail: false)
    private lazy var detailToolbar = buildToolbar(detail: true)
    private let detailTitle = DetailTitleView(frame: .zero)
    private var transition: DetailTransition?
    // A grid scroll may finish the closing animation before the wall has
    // decoded its first tile. Lend at most one immutable frame to a reopen.
    private var recentDetail: (item: MediaItem, revision: Int, image: CGImage, id: UUID)?
    private var detailGesture: DetailGesture?
    private var returningDetail: DetailGesture?
    private let detailReturn = GestureAnimation()
    private var transitioningMode = false
    private var gestures = BrowserGestures()
    private var gestureListing = -1
    let historySwipe = FolderHistorySwipe()
    var swipeTrackingEnabled: () -> Bool = { NSEvent.isSwipeTrackingFromScrollEventsEnabled }
    private var forceClick: ForceClick?
    var previewAtPoint: (BrowserController, Int) -> Void = { browser, row in
        QuickLookPresenter.shared.show(browser: browser, startingAt: row)
    }
    private var statusClearToken: UInt64 = 0
    private let byteFormatter = ByteCountFormatter()
    private let searchField = BrowserSearchField()
    private let compactSearch = NSPopover()
    private let commandWindow: () -> NSWindow?
    var activeTextEditor: NSTextView? {
        commandWindow()?.firstResponder as? NSTextView
    }

    /// 右键菜单有明确的文件目标；键盘命令还要求焦点就在当前内容视图。
    var canUseFileMenu: Bool {
        guard let window, commandWindow() === window, window.attachedSheet == nil, detailGesture == nil,
              !filterPopover.isShown, !compactSearch.isShown else { return false }
        switch viewMode {
        case .list: return !listController.table.isSelectingFromBlank
        case .grid:
            return !gridController.collection.isTrackingGesture && gridController.pinch.gesture == nil && !historySwipe.isTracking
        case .single:
            return !singleController.pager.isTracking && !singleController.pager.coversCenter &&
                !canvas.isMagnifying && !singleController.isScrubbingTimeline
        }
    }

    var hasFileFocus: Bool {
        guard canUseFileMenu, let responder = window?.firstResponder else { return false }
        if let event = NSApp.currentEvent, event.type == .keyDown, event.modifierFlags.contains(.command) {
            guard !event.isARepeat, event.window == nil || event.window === window else { return false }
        }
        switch viewMode {
        case .list:
            // NSTableView 拖选时先更新高亮，松开后才提交给 session。
            return responder === listController.table && listController.table.selectedRowIndexes == session.selection
        case .grid: return responder === gridController.collection
        case .single: return responder === canvas
        }
    }

    private let filterPopover = NSPopover()
    private let filterChoices = PhotoFilterChoices()
    private var liveBadgeRevision = 0
    private let pathControl = FolderAddressBar()
    var pathPasteboard = AppPreferences.pasteboard
    var openTerminalDirectory: (URL, URL, @escaping (Error?) -> Void) -> Void = { directory, terminal, done in
        NSWorkspace.shared.open([directory], withApplicationAt: terminal,
                                configuration: NSWorkspace.OpenConfiguration()) { _, error in done(error) }
    }
    private var lastDisplayedDirectory: URL?
    private var backHistory: [URL] = []
    private var forwardHistory: [URL] = []
    private var browseMode: ViewMode = .grid
    private var selectionBeforePreview: (directory: URL?, selection: BrowserSession.SelectionSnapshot)?
    private var metadataActionID = 0
    let fileOperations: FileOperations
    let fileClipboard: FileClipboard
    let sshActions = SSHFileActions()
    private let emptyTitle = Theme.label("", size: 17, weight: .medium, color: Theme.primaryText)
    private let emptyAction = NSButton(title: L("打开文件夹…"), target: nil, action: nil)
    private let emptyState = NSStackView()

    private var splitController: BrowserSplitViewController!
    private var viewMode: ViewMode = .grid
    private weak var installed: NSViewController?
    private var keyMonitor: Any?
    /// 当前目录的变更监听：内核推事件，收到才重读这一层，不轮询、不扫整棵库。
    private let directoryWatcher = DirectoryWatcher()
    private var memoryPressureMonitor: MemoryPressureMonitor?
    private(set) var memoryPressureLevel: MemoryPressureLevel = .normal

    /// Sidebar and inspector visibility live in the split items: AppKit then owns the collapse
    /// animation and the toolbar state cannot disagree with what is on screen.
    private var sidebarVisible: Bool {
        get { !splitController.isSidebarCollapsed }
        set { splitController.isSidebarCollapsed = !newValue }
    }

    private var inspectorVisible: Bool {
        get { !splitController.isInspectorCollapsed }
        set { splitController.isInspectorCollapsed = !newValue }
    }

    init(fileOperations: FileOperations = .shared, fileClipboard: FileClipboard = .shared,
         commandWindow: @escaping () -> NSWindow? = { NSApp.keyWindow }) {
        let session = BrowserSession(fileOperations: fileOperations)
        self.session = session
        self.commandWindow = commandWindow
        self.fileOperations = fileOperations
        self.fileClipboard = fileClipboard
        let window = BrowserWindow(contentRect: NSRect(x: 0, y: 0, width: 1320, height: 860),
            // `.fullSizeContentView` is what makes the toolbar's glass sit over the content instead
            // of leaving the system's titlebar backing as an empty 52pt band at the top: the split
            // items still get an `NSTitlebarBackgroundView`, but with content underneath it, it is
            // the glass the system draws rather than a strip that covers the first row.
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        listController = MediaListViewController(session: session)
        gridController = MediaGridViewController(session: session)
        singleController = SinglePhotoViewController(session: session)
        super.init(window: window)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.onSideButtonNavigate = { [weak self] direction in
            self?.handleMouseSideNavigation(direction)
        }
        window.routeInput = { [weak self] event in self?.routeInput(event) ?? false }
        window.onQuickLook = { [weak self] event in
            self?.quickLook(at: event.locationInWindow, flags: event.modifierFlags) ?? false
        }
        window.title = "RawGlance"
        window.contentMinSize = Self.minimumUsableSize
        window.minSize = Self.minimumUsableSize
        // The frame is restored by hand rather than through `setFrameAutosaveName`: AppKit
        // re-applies an autosaved frame after `init` returns (and after any `setFrame` in it),
        // which silently keeps a window too narrow for the sidebar, grid and inspector.
        window.collectionBehavior = [.fullScreenPrimary]
        window.contentViewController = buildShell()
        window.toolbar = browsingToolbar
        window.toolbarStyle = .unified
        wire()
        refreshUI(force: true)
        // 工具栏那一组控件的文字/启用状态也要在启动时就位：以前只有切视图或点一下 −/+
        // 才会同步，所以刚打开时「每行 N 张」是空白的。
        syncModeSelection()
        focusContent()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The window's opening size: wide enough for a grid next to the sidebar and the inspector,
    /// and short enough to fit a laptop screen. Clamped to the display at runtime.
    static let openingSize = NSSize(width: 1280, height: 800)
    /// Below this the sidebar, content and inspector cannot all be shown usefully.
    static let minimumUsableSize = NSSize(width: 900, height: 560)
    private static let frameDefaultsKey = "PhotoBrowser.WindowFrame"

    private var hasRestoredWindowFrame = false
    private var inFullScreenSession = false

    override func showWindow(_ sender: Any?) {
        // 打开外部文件、点击 Dock 图标重新显示窗口时，沿用当前窗口状态。
        if !hasRestoredWindowFrame, let window, !window.styleMask.contains(.fullScreen) {
            restoreWindowFrame(window)
        }
        super.showWindow(sender)
        hasRestoredWindowFrame = true
        session.resumeBrowsing()
    }

    func showMainWindow() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        focusContent()
    }

    @objc func showMainWindowAction() {
        showMainWindow()
    }

    func stopMediaTasks() {
        recentDetail = nil
        cancelGestures()
        AppDelegate.cancelPendingOpen()
        session.suspendBrowsing()
        transition?.finish()
        gridController.setLoadingAllowed(false)
        listController.setLoadingAllowed(false)
        singleController.stopMediaPlayback()
        // An explicit export may still be using the read-only channel.
        if fileOperations.hasPendingWrites {
            fileOperations.notifyWhenIdle { [weak self] in
                if self?.session.browsingSuspended != false { SSHLibraryStore.shared.disconnect() }
            }
        } else {
            SSHLibraryStore.shared.disconnect()
        }
        inspector.cancelPendingReads()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === window, !AppDelegate.isRunningTests else { return true }
        stopMediaTasks()
        QuickLookPresenter.shared.closeIfVisible()
        switch AppPreferences.closeWindowBehavior {
        case .keepRunning:
            sender.orderOut(nil)
            return false
        case .quitApp:
            NSApp.terminate(nil)
            return false
        }
    }

    /// 1280 × 800 仅是首次打开的默认值。重开时只受当前可用屏幕范围限制。
    private func restoreWindowFrame(_ window: NSWindow) {
        let saved = BrowserStorage.defaults.string(forKey: Self.frameDefaultsKey).map(NSRectFromString)
        let screen = (window.screen ?? NSScreen.main)?.visibleFrame
        let frame = Self.restoredFrame(saved: saved, initial: window.frame,
                                       screens: NSScreen.screens.map(\.visibleFrame), fallback: screen)
        if window.frame != frame { window.setFrame(frame, display: false) }
    }

    static func restoredFrame(saved: NSRect?, initial: NSRect, screens: [NSRect], fallback: NSRect?) -> NSRect {
        guard let saved, saved.minX.isFinite, saved.minY.isFinite,
              saved.width.isFinite, saved.height.isFinite,
              saved.width >= minimumUsableSize.width, saved.height >= minimumUsableSize.height else {
            guard let fallback else { return NSRect(origin: initial.origin, size: openingSize) }
            let width = min(openingSize.width, max(minimumUsableSize.width, fallback.width - 40))
            let height = min(openingSize.height, max(minimumUsableSize.height, fallback.height - 40))
            return NSRect(x: floor(fallback.midX - width / 2), y: floor(fallback.midY - height / 2),
                          width: width, height: height)
        }
        // 多屏时取与原窗口重叠最多的屏幕。显示器拔掉后保留原尺寸，移回可见区域。
        func overlap(_ screen: NSRect) -> CGFloat {
            let area = saved.intersection(screen)
            return area.isEmpty ? 0 : area.width * area.height
        }
        let matched = screens.filter { $0.intersects(saved) }.max { overlap($0) < overlap($1) }
        guard let visible = matched ?? fallback else { return saved }
        let width = min(saved.width, visible.width)
        let height = min(saved.height, visible.height)
        let x = min(max(saved.minX, visible.minX), visible.maxX - width)
        let y = min(max(saved.minY, visible.minY), visible.maxY - height)
        return NSRect(x: x, y: y, width: width, height: height)
    }

    // 全屏过渡期间 styleMask 可能尚未更新或已经恢复，不能把中间帧存为普通窗口。
    func windowWillEnterFullScreen(_ notification: Notification) { inFullScreenSession = true }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { inFullScreenSession = false }
    func windowDidExitFullScreen(_ notification: Notification) { inFullScreenSession = false }

    func windowDidMove(_ notification: Notification) { saveFrame() }
    func windowDidResize(_ notification: Notification) {
        cancelDetailGesture()
        historySwipe.cancel()
        saveFrame()
    }

    private func saveFrame() {
        guard hasRestoredWindowFrame, !transitioningMode, let window else { return }
        transition?.finish()
        guard window.isVisible, !window.isMiniaturized, !transitioningMode,
              !inFullScreenSession, !window.styleMask.contains(.fullScreen) else { return }
        BrowserStorage.defaults.set(NSStringFromRect(window.frame), forKey: Self.frameDefaultsKey)
    }

    deinit {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    // MARK: - Layout

    /// Builds the native shell: an `NSSplitViewController` holding the sidebar, the content
    /// column and the inspector.
    ///
    /// The three panes used to be positioned by hand inside the window, which is why none of
    /// AppKit's sidebar behaviour — material, collapse animation, divider, full-screen handling —
    /// was available, and why the "toolbar" had to be drawn by the app as well.
    private func buildShell() -> NSViewController {
        contentColumn.fillColor = Theme.canvas
        contentHost.translatesAutoresizingMaskIntoConstraints = false
        statusBar.translatesAutoresizingMaskIntoConstraints = false
        contentColumn.addSubview(contentHost)
        contentColumn.addSubview(statusSeparator)
        contentColumn.addSubview(statusBar)
        buildStatusBar()
        buildEmptyState()
        NSLayoutConstraint.activate([
            contentHost.topAnchor.constraint(equalTo: contentColumn.topAnchor),
            contentHost.leadingAnchor.constraint(equalTo: contentColumn.leadingAnchor),
            contentHost.trailingAnchor.constraint(equalTo: contentColumn.trailingAnchor),
            contentHost.bottomAnchor.constraint(equalTo: contentColumn.bottomAnchor),
            statusSeparator.leadingAnchor.constraint(equalTo: contentColumn.leadingAnchor),
            statusSeparator.trailingAnchor.constraint(equalTo: contentColumn.trailingAnchor),
            statusSeparator.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            statusBar.leadingAnchor.constraint(equalTo: contentColumn.leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: contentColumn.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: contentColumn.bottomAnchor),
            statusBar.heightAnchor.constraint(equalToConstant: 28)
        ])
        splitController = BrowserSplitViewController(sidebar: sidebar, content: contentColumn,
                                                     inspector: inspector)
        return splitController
    }


    // MARK: - Toolbar

    /// The window's real toolbar: every control in it is a system control, so macOS 27 draws the
    /// glass grouping, the overflow behaviour and the light/dark appearance itself.
    private func buildToolbar(detail: Bool) -> NSToolbar {
        let toolbar = NSToolbar(identifier: detail ? "RawGlance.DetailToolbar" : "PhotoBrowserToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = !detail
        if detail { toolbar.centeredItemIdentifiers = [.detailTitle] }
        return toolbar
    }

    private func configureSearchField(_ field: NSSearchField) {
        field.placeholderString = L("筛选文件名")
        field.target = self
        field.action = #selector(searchChanged(_:))
        field.sendsSearchStringImmediately = true
        field.stringValue = session.searchText
    }

    /// What the content area shows before a folder is open. System views only.
    private func buildEmptyState() {
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "photo.on.rectangle.angled", accessibilityDescription: nil)
        icon.contentTintColor = Theme.accent
        icon.widthAnchor.constraint(equalToConstant: 52).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 52).isActive = true
        emptyState.orientation = .vertical
        emptyState.alignment = .centerX
        emptyState.spacing = 14
        emptyState.translatesAutoresizingMaskIntoConstraints = false
        emptyAction.target = self
        emptyAction.action = #selector(performEmptyAction)
        [icon, emptyTitle, emptyAction].forEach { emptyState.addArrangedSubview($0) }
    }


    @objc private func performEmptyAction() {
        if session.directory == nil { openFolder() }
        else if session.loadError != nil { reloadFolder() }
        else if viewMode == .single && !session.items.isEmpty { goBack() }
        else if !session.searchText.isEmpty {
            searchField.stringValue = ""
            session.searchText = ""
            focusContent()
        } else if session.filters.hasMetadata &&
                    (session.photoCatalog.progress != nil || session.photoCatalog.pendingCount > 0) {
            if !filterPopover.isShown { showFilters() }
        } else if !session.filters.isEmpty {
            session.filters = PhotoFilters()
            focusContent()
        }
    }

    private func updateEmptyState() {
        let noPreview = viewMode == .single && session.current?.isDirectory != false
        emptyState.isHidden = !session.items.isEmpty && !noPreview
        guard !emptyState.isHidden else { return }
        let title: String
        let action: String?
        if session.directory == nil {
            title = "RawGlance"; action = L("打开文件夹…")
        } else if session.isLoading {
            title = L("正在读取…"); action = nil
        } else if session.loadError != nil {
            title = session.waitingForNetworkMount ? L("网络共享已断开，请在访达中重新连接。") : L("文件夹不可用")
            action = L("重试")
        } else if noPreview && !session.items.isEmpty {
            title = L("未选择可预览的文件"); action = L("返回%@", browseMode.title)
        } else if !session.searchText.isEmpty {
            title = L("没有搜索结果"); action = L("清空搜索")
        } else if session.filters.hasMetadata && session.photoCatalog.loadingCache {
            title = L("正在读取缓存…"); action = nil
        } else if session.filters.hasMetadata && session.photoCatalog.progress != nil {
            title = L("正在补读拍摄信息…"); action = L("查看进度")
        } else if session.filters.hasMetadata && session.photoCatalog.pendingCount > 0 {
            title = L("暂无匹配项，%@ 张待补读", String(session.photoCatalog.pendingCount)); action = L("查看筛选")
        } else if !session.filters.isEmpty && session.totalUnfilteredCount > 0 {
            title = L("没有符合筛选条件的项目"); action = L("清除筛选")
        } else {
            title = L("文件夹为空"); action = nil
        }
        emptyTitle.stringValue = title
        emptyAction.title = action ?? ""
        emptyAction.isHidden = action == nil
    }

    func submitAddress(_ text: String) {
        AppDelegate.cancelPendingOpen()
        let previous = session.directory
        pathControl.showError(nil)
        setStatus(L("正在检查路径…"), .opening)
        openCheckedFolder(previous: previous) {
            FolderAddressBar.destination(for: text, relativeTo: previous)
        }
    }

    /// Explicit files from Finder share one real directory and its normal
    /// navigation history. Do not hand unsupported types back to LaunchServices.
    func openExternalFiles(_ urls: [URL]) {
        guard let first = urls.first, urls.allSatisfy(\.isFileURL) else { return }
        if viewMode == .single { dismissDetail(animated: false) }
        transition?.finish()
        setStatus(L("正在打开 %@…", first.lastPathComponent), .opening)
        openCheckedFolder(previous: session.directory, files: urls) {
            first.deletingLastPathComponent().standardizedFileURL
        }
    }

    private func openCheckedFolder(previous: URL?, files: [URL] = [], selectingFolder: URL? = nil,
                                   resolve: @escaping @Sendable () -> URL?) {
        session.loadAddress(resolve: resolve, openingFiles: !files.isEmpty || selectingFolder != nil) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let folder):
                self.recordNavigation(from: previous, to: folder)
                if previous?.browsingPath != folder.browsingPath || !files.isEmpty { self.searchField.stringValue = "" }
                if !AppDelegate.isRunningTests { AppPreferences.lastOpenedDirectoryPath = folder.browsingPath }
                self.sidebar.selectDirectory(folder)
                self.directoryWatcher.watch(folder)
                self.pathControl.finishEditing()
                self.switchMode(self.browseMode)
                self.focusContent()
                if !files.isEmpty { self.revealExternalFiles(files) }
                if let selectingFolder, let index = self.session.index(of: selectingFolder),
                   self.session.item(at: index)?.isDirectory == true {
                    self.session.select(index: index)
                    self.revealBrowserItem(at: index)
                }
            case .failure(let error):
                if error is CancellationError {
                    if self.statusKind == .opening { self.setStatus("") }
                } else if files.isEmpty { self.reportAddressError(Self.addressErrorMessage(error)) }
                else { self.setStatus(Self.addressErrorMessage(error), .error) }
            }
        }
    }

    private func revealExternalFiles(_ files: [URL]) {
        let requested = Set(files)
        let available = session.unfilteredItems.filter { !$0.isDirectory && requested.contains($0.url) }
        guard !available.isEmpty else {
            setStatus(L("无法打开：%@", files[0].lastPathComponent), .error)
            return
        }
        // Retain compatible filters. Opening a specific photograph should
        // still work if it has just been exported or has no cached metadata.
        var filters = session.filters
        for item in available where !filters.isEmpty {
            if !filters.extensions.isEmpty, !filters.extensions.contains(item.url.pathExtension.lowercased()) {
                filters.extensions.removeAll()
            }
            if filters.hasMetadata && !session.photoCatalog.matches(item, filters: filters) {
                filters.cameras = []
                filters.lenses = []
                filters.dates = []
            }
        }
        if filters != session.filters { session.applyFiltersForFileOpen(filters) }
        let selected = IndexSet(session.items.indices.filter { !session.items[$0].isDirectory &&
            requested.contains(session.items[$0].url) })
        session.setSelection(selected)
        let first = session.index(of: files[0]).flatMap { selected.contains($0) ? $0 : nil } ?? selected.first
        revealBrowserItem(at: first)
        if requested.count == 1, let first, session.item(at: first).map(canPreview) == true {
            presentDetail(at: first)
        } else if selected.count < requested.count {
            setStatus(L("仅选中当前文件夹内可用的 %@ 项", String(selected.count)))
        }
    }

    private func reportAddressError(_ message: String) {
        pathControl.showError(message)
        setStatus(message, .error)
    }

    private static func addressErrorMessage(_ error: Error) -> String {
        let error = error as NSError
        switch (error.domain, error.code) {
        case (NSCocoaErrorDomain, NSFileReadInvalidFileNameError):
            return L("请输入文件夹路径。网络卷请先挂载。")
        case (NSPOSIXErrorDomain, Int(ENOENT)), (NSCocoaErrorDomain, NSFileReadNoSuchFileError),
             (NSCocoaErrorDomain, NSFileNoSuchFileError):
            return L("找不到这个文件夹，请检查路径或确认所在卷已挂载。")
        case (NSPOSIXErrorDomain, Int(ENOTDIR)):
            return L("输入的路径不是文件夹。")
        case (NSPOSIXErrorDomain, Int(EACCES)), (NSPOSIXErrorDomain, Int(EPERM)),
             (NSCocoaErrorDomain, NSFileReadNoPermissionError):
            return L("没有权限读取这个文件夹。")
        default:
            return L("无法打开输入的路径（%@）", error.localizedDescription)
        }
    }

    private func buildStatusBar() {
        pathControl.translatesAutoresizingMaskIntoConstraints = false
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.isHidden = true
        spinner.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.lineBreakMode = .byTruncatingMiddle
        statusLabel.alignment = .right
        statusLabel.isHidden = true
        statusLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        statusLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 320).isActive = true

        selectionLabel.translatesAutoresizingMaskIntoConstraints = false
        selectionLabel.lineBreakMode = .byTruncatingMiddle
        selectionLabel.alignment = .right
        selectionLabel.isHidden = true
        selectionLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        selectionLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 280).isActive = true

        statsLabel.translatesAutoresizingMaskIntoConstraints = false
        statsLabel.alignment = .right
        statsLabel.isHidden = true
        statsLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        statsLabel.setContentHuggingPriority(.required, for: .horizontal)

        rightStatusStack.orientation = .horizontal
        rightStatusStack.alignment = .centerY
        rightStatusStack.spacing = 8
        rightStatusStack.detachesHiddenViews = true
        rightStatusStack.translatesAutoresizingMaskIntoConstraints = false
        rightStatusStack.setContentHuggingPriority(.required, for: .horizontal)
        rightStatusStack.setContentCompressionResistancePriority(.required, for: .horizontal)
        for view in [spinner, statusLabel, selectionLabel, statsLabel] {
            rightStatusStack.addArrangedSubview(view)
        }

        detailStatusBackground.translatesAutoresizingMaskIntoConstraints = false
        detailStatusBackground.fillColor = .windowBackgroundColor
        detailStatusBackground.layer?.cornerRadius = 11
        detailStatusBackground.layer?.cornerCurve = .continuous
        detailStatusBackground.alphaValue = 0.94
        detailStatusBackground.isHidden = true
        statusBar.addSubview(detailStatusBackground)
        statusBar.addSubview(pathControl)
        statusBar.addSubview(rightStatusStack)
        NSLayoutConstraint.activate([
            pathControl.leadingAnchor.constraint(equalTo: statusBar.leadingAnchor, constant: 10),
            pathControl.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
            pathControl.heightAnchor.constraint(equalToConstant: 22),
            pathControl.trailingAnchor.constraint(equalTo: rightStatusStack.leadingAnchor, constant: -12),
            rightStatusStack.trailingAnchor.constraint(equalTo: statusBar.trailingAnchor, constant: -14),
            rightStatusStack.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
            detailStatusBackground.leadingAnchor.constraint(equalTo: rightStatusStack.leadingAnchor, constant: -9),
            detailStatusBackground.trailingAnchor.constraint(equalTo: rightStatusStack.trailingAnchor, constant: 9),
            detailStatusBackground.centerYAnchor.constraint(equalTo: rightStatusStack.centerYAnchor),
            detailStatusBackground.heightAnchor.constraint(equalToConstant: 22)
        ])
    }

    /// The selection and the effective allocation are separate. A pressure event
    /// never writes defaults, changes the draft, or clears the disk cache.
    func applyMemoryBudget(defaults: UserDefaults = BrowserStorage.defaults) {
        let budget = ThumbnailMemoryStore.memoryBudget(defaults: defaults, pressure: memoryPressureLevel)
        ThumbnailMemoryStore.shared.setBudget(budget.sharedBytes)
        gridController.thumbnails.setMemoryBudget(budget.gridBytes)
        listController.thumbnails.setMemoryBudget(budget.listBytes)
    }

    func updateMemoryPressure(_ level: MemoryPressureLevel) {
        guard memoryPressureLevel != level else { return }
        memoryPressureLevel = level
        applyMemoryBudget()
        ThumbnailCache.shared.setMemoryPressure(level)
        if !level.allowsPrefetch {
            recentDetail = nil
            cancelGestures()
            ThumbnailMemoryStore.shared.removeAll()
            VideoPosterStore.shared.removeAll()
            MetadataStore.shared.releaseCachedValues()
            if !inspectorVisible { inspector.releasePreview() }
            DirectoryIndexCache.shared.releaseHistory(keeping: session.directory)
        }
        pipeline.setMemoryPressure(level)
        singleController.setVideoMemoryPressure(level)
        singleController.updateDetail()
        gridController.setMemoryPressure(level)
        listController.thumbnails.setMemoryPressure(level)
        SettingsWindowController.shared.memoryPressureChanged(level)
    }

    // MARK: - Window input

    func windowDidResignKey(_ notification: Notification) { cancelGestures() }
    func windowWillClose(_ notification: Notification) { cancelGestures() }

    func windowWillMiniaturize(_ notification: Notification) {
        cancelGestures()
        singleController.pauseForMiniaturization()
    }
    func windowWillBeginSheet(_ notification: Notification) { cancelGestures() }

    private func cancelGestures(keepingGridMotion: Bool = false) {
        forceClick = nil
        gestures.cancel()
        cancelDetailGesture()
        historySwipe.cancel()
        if keepingGridMotion { gridController.pinch.discardPictures() }
        else { gridController.pinch.clear() }
        singleController.cancelTimeline()
        canvas.cancelPress()
        canvas.cancelGestures()
    }

    private func gestureRegion(at point: NSPoint) -> BrowserGestures.Region {
        guard contentHost.bounds.contains(contentHost.convert(point, from: nil)),
              window?.contentLayoutRect.contains(point) == true else { return .system }
        switch viewMode {
        case .single:
            if singleController.timelineContains(point) { return .timeline }
            return canvas.bounds.contains(canvas.convert(point, from: nil)) ? .canvas : .system
        case .list: return listController.view.frame.contains(contentHost.convert(point, from: nil)) ? .list : .system
        case .grid: return gridController.view.frame.contains(contentHost.convert(point, from: nil)) ? .grid : .system
        }
    }

    /// One entry for the content column, including transparent edge buttons.
    /// Returning false leaves the event (and AppKit's scrolling) untouched.
    func routeInput(_ event: NSEvent) -> Bool {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            // Resolve a tap at the visible location before touching layout.
            cancelGestures(keepingGridMotion: gridController.pinch.isSettling &&
                gestureRegion(at: event.locationInWindow) == .grid && event.type != .otherMouseDown)
            if transition != nil, gestureRegion(at: event.locationInWindow) != .system { transition?.finish() }
            if event.type == .leftMouseDown { prepareForceClick(event) }
            return false
        case .leftMouseDragged:
            if let press = forceClick, !press.contains(event.locationInWindow) { forceClick = nil }
            return false
        case .leftMouseUp:
            forceClick = nil
            return false
        case .pressure:
            if event.stage == 0 { forceClick = nil }
            guard forceClick != nil, event.stage == 2 else { return false }
            return quickLook(at: event.locationInWindow, flags: event.modifierFlags)
        case .scrollWheel, .magnify, .smartMagnify, .swipe: break
        default: return false
        }
        let point = event.locationInWindow
        if (event.type == .scrollWheel || event.type == .magnify) && event.phase.contains(.began) {
            forceClick = nil
            singleController.cancelTimeline()
            if detailGesture?.pull != nil {
                cancelDetailGesture()
                canvas.cancelScrolling()
            }
        }
        let region = gestureRegion(at: point)
        let owner: BrowserGestures.Region
        switch event.type {
        case .scrollWheel:
            owner = gestures.scroll(phase: event.phase, momentum: event.momentumPhase, over: region)
        case .magnify:
            owner = gestures.magnify(phase: event.phase, over: region)
        default: owner = region
        }
        if owner == .ignored { return true }
        if owner == .system { return false }
        if owner == .timeline {
            guard event.type == .scrollWheel, !event.phase.isEmpty || !event.momentumPhase.isEmpty else { return false }
            if event.phase.contains(.began) {
                cancelDetailGesture()
                transition?.finish()
                canvas.cancelScrolling()
            }
            singleController.scrollTimeline(event)
            return true
        }
        if event.type == .magnify, owner == .grid || owner == .canvas {
            handleMagnification(event, owner: owner)
            return true
        }
        if event.type != .scrollWheel || event.momentumPhase.isEmpty {
            if let detailGesture {
                // Continue the one vertical sequence that owns the transition.
                guard detailGesture.pull != nil, owner == .canvas, event.type == .scrollWheel,
                      !event.phase.isEmpty else { return true }
            } else if returningDetail?.pull == nil || owner != .canvas ||
                        event.type != .scrollWheel || event.phase.isEmpty {
                cancelDetailGesture()
                transition?.finish()
            }
        }
        if owner == .grid {
            switch event.type {
            case .scrollWheel:
                return historySwipe.scroll(event, in: gridController, enabled: swipeTrackingEnabled(),
                    back: backHistory.last, forward: forwardHistory.last) { [weak self] direction, folder in
                        guard let self, self.viewMode == .grid, self.window?.attachedSheet == nil else { return }
                        if direction < 0, self.backHistory.last == folder { self.goBack() }
                        if direction > 0, self.forwardHistory.last == folder { self.goForward() }
                    }
            case .swipe:
                guard !historySwipe.isTracking, !gridController.collection.isTrackingGesture,
                      gridController.pinch.gesture == nil, abs(event.deltaX) > abs(event.deltaY) else { return false }
                if event.deltaX > 0 { goBack() } else { goForward() }
                return true
            default: return false
            }
        }
        guard owner == .canvas else { return false }
        switch event.type {
        case .scrollWheel:
            canvas.handleScroll(dx: event.scrollingDeltaX, dy: event.scrollingDeltaY,
                precise: event.hasPreciseScrollingDeltas, phase: event.phase, momentum: event.momentumPhase,
                timestamp: event.timestamp, inverted: event.isDirectionInvertedFromDevice,
                anchor: canvas.convert(point, from: nil),
                allowsPaging: !event.phase.contains(.began) || swipeTrackingEnabled())
            if returningDetail != nil, singleController.pager.isTracking { cancelDetailGesture() }
        case .smartMagnify: canvas.smartMagnify(with: event)
        case .swipe: canvas.swipe(with: event)
        default: return false
        }
        return true
    }

    private func wire() {
        memoryPressureMonitor = MemoryPressureMonitor { [weak self] level in
            self?.updateMemoryPressure(level)
        }
        inspector.onReload = { [weak self] in self?.reloadExif() }
        inspector.onMetadataLoaded = { [weak self] item, metadata in
            guard item.isPhoto else { return }
            self?.session.mergeMetadata(PhotoMetadata(exif: metadata), for: item)
        }
        session.onMetadataChange = { [weak self] in
            guard let self, !self.session.browsingSuspended else { return }
            if self.filterPopover.isShown { self.filterChoices.update(from: self.session) }
            if self.liveBadgeRevision != self.session.photoCatalog.liveRevision {
                self.liveBadgeRevision = self.session.photoCatalog.liveRevision
                if self.viewMode == .grid { self.gridController.refreshLiveBadges() }
                if self.viewMode == .list { self.listController.refreshLiveBadges() }
            }
            if self.viewMode == .single {
                self.updateDetailTitle()
                self.singleController.refreshLivePhotoAvailability()
            }
            if self.session.filters.hasMetadata { self.updateEmptyState() }
            self.updateFilterButton()
        }
        canvas.exportPromise = { [weak self] url in
            guard let self, let current = self.session.current, current.url == url else { return nil }
            return SSHExportPromise.provider(current, operations: self.fileOperations)
        }
        gridController.browser = self
        listController.browser = self
        singleController.browser = self
        session.onWillChangeFiles = { [weak self] change in
            guard let self, self.window?.isVisible == true, !self.session.browsingSuspended,
                  self.memoryPressureLevel == .normal, !self.transitioningMode, self.transition == nil,
                  !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
            switch self.viewMode {
            case .grid: self.gridController.prepareFileChange(change)
            case .list: self.listController.prepareFileChange(change)
            case .single: break
            }
        }
        session.onWillFilter = { [weak self] in
            guard let self else { return }
            switch self.browseMode {
            case .grid: self.gridController.captureFilterAnchor()
            case .list: self.listController.captureFilterAnchor()
            case .single: break
            }
        }
        session.onChange = { [weak self] in self?.refreshUI() }
        session.onEditCommitted = { [weak self] verb, change in
            self?.selectionBeforePreview?.selection.followRename(change)
            self?.recordFileOperation(kind: change.destination == nil ? .createFolder : .rename,
                                      verb: verb, changes: [change])
        }
        session.onStatus = { [weak self] text, kind in self?.setStatus(text, kind) }
        pathControl.onNavigate = { [weak self] url in
            guard let self else { return }
            self.switchMode(self.browseMode)
            self.open(url)
        }
        pathControl.onSubmit = { [weak self] text in self?.submitAddress(text) }
        pathControl.onCancel = { [weak self] in
            guard let self, self.session.cancelAddressCheck() else { return }
            self.setStatus(L("已取消路径检查"))
        }
        pathControl.onDirectoryAction = { [weak self] action, folder in
            self?.performDirectoryAction(action, folder: folder)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(librariesChanged),
            name: SSHLibraryStore.changed, object: nil)
        sidebar.onAddLibrary = { [weak self] in
            guard let self else { return }
            SettingsWindowController.shared.addSSHLibrary(browser: self)
        }
        sidebar.onSelect = { [weak self] url in
            guard let self else { return }
            self.switchMode(self.browseMode)
            self.open(url)
        }
        directoryWatcher.onChange = { [weak self] in self?.watchedDirectoryChanged() }
        NotificationCenter.default.addObserver(self, selector: #selector(applicationActivated),
            name: NSApplication.didBecomeActiveNotification, object: nil)
        // 挂载/卸载/改名都是系统推的通知：零 I/O，只是让侧栏的卷列表立刻跟上。
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification,
                     NSWorkspace.didRenameVolumeNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(volumesChanged),
                                                             name: name, object: nil)
        }
        inspector.isHidden = false
        inspector.previewVolume = { [weak session] in session?.volume ?? .unknown }
        inspector.previewImageProvider = { [weak self] item in
            guard let self else { return nil }
            if let index = self.session.selection.first, self.session.item(at: index)?.url == item.url {
                if let gridHit = self.gridController.thumbnails.preview(at: index, matching: item)?.image {
                    return gridHit
                }
            }
            if let shared = ThumbnailMemoryStore.shared.preview(
                url: item.url,
                version: item.version,
                edge: 256
            )?.image {
                return shared
            }
            if self.viewMode == .single, self.singleController.isShowing(item), let big = self.canvas.displayedImage {
                return big
            }
            return nil
        }
        singleController.onStatus = { [weak self] text in
            guard let self else { return }
            if !self.canvas.isMagnifying { self.syncZoomSelection() }
            if self.canvas.zoom > 1, self.viewMode == .single {
                guard !self.statusKind.isError, ![.busy, .cancelling, .metadata].contains(self.statusKind) else { return }
                if self.canvas.isMagnifying, self.statusKind == .zoom, self.statusLabel.stringValue == text { return }
                self.setStatus(text, .zoom)
            } else if self.statusKind == .zoom {
                self.setStatus("")
            }
        }
        singleController.onExitPreview = { [weak self] in
            guard let self, self.viewMode == .single else { return }
            self.switchMode(self.browseMode)
            self.focusContent()
        }
        singleController.pager.pullDown = { [weak self] offset, phase in
            self?.handlePullDown(offset, phase: phase)
        }
        singleController.backdropProvider = { [weak self] index, item in
            guard let self else { return nil }
            if self.session.item(at: index)?.url == item.url,
               let gridHit = self.gridController.thumbnails.preview(at: index, matching: item)?.image {
                return gridHit
            }
            if let sharedHit = ThumbnailMemoryStore.shared.preview(
                url: item.url,
                version: item.version,
                edge: 1
            )?.image {
                return sharedHit
            }
            if self.session.item(at: index)?.url == item.url,
               let listHit = self.listController.thumbnails.preview(at: index, matching: item)?.image {
                return listHit
            }
            return nil
        }
        singleController.onItemShown = { [weak self] item in
            guard let self, self.viewMode == .single else { return }
            self.singleController.refreshLivePhotoAvailability()
            if self.inspectorVisible { self.inspector.show(item: item) }
        }
        let failedRead: (URL, Error) -> Void = { [weak session] url, error in
            session?.networkReadFailed(url, error: error)
        }
        gridController.thumbnails.onNetworkReadFailure = failedRead
        listController.thumbnails.onNetworkReadFailure = failedRead
        pipeline.onNetworkReadFailure = failedRead
        session.onNetworkRecovery = { [weak self] urls in
            guard let self else { return }
            self.directoryWatcher.watch(self.session.directory)
            self.gridController.retryNetworkFailures(urls)
            self.listController.thumbnails.retryNetworkFailures(urls)
            self.pipeline.retryNetworkFailures(urls)
            self.singleController.retryPlayback(afterRecoveryOf: urls)
        }
        gridController.thumbnails.onReady = { [weak self] index in
            guard let self, self.viewMode == .grid else { return }
            self.gridController.reloadItemIfVisible(index)
            self.updateStats()
        }
        listController.thumbnails.onReady = { [weak self] index in
            guard let self, self.viewMode == .list else { return }
            self.listController.refreshVisibleRow(index)
            self.updateStats()
        }
        // 文件操作走主菜单，文字输入交回 AppKit。大图自己处理方向键、空格和 Esc。
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            guard event.window === self.window else { return event }
            if self.window?.firstResponder is NSTextView || self.window?.attachedSheet != nil { return event }
            if self.viewMode == .list, self.listController.table.isSelectingFromBlank {
                if event.keyCode == 53 { self.listController.table.cancelBlankSelection() }
                return nil
            }
            if self.viewMode == .grid, self.gridController.collection.isTrackingGesture {
                if event.keyCode == 53 { self.gridController.collection.cancelMarquee() }
                return nil
            }
            if event.keyCode == 53, self.detailGesture != nil || self.historySwipe.isTracking || self.singleController.isScrubbingTimeline ||
                self.singleController.pager.isTracking || self.canvas.isMagnifying ||
                self.gridController.pinch.gesture != nil {
                self.cancelGestures()
                return nil
            }
            if event.keyCode == 49, event.isARepeat,
               event.modifierFlags.intersection([.command, .control, .option]).isEmpty { return nil }
            if event.keyCode == 53, self.fileOperations.isRunning {
                self.fileOperations.cancel()
                self.setStatus(L("正在取消…"), .cancelling)
                return nil
            }
            if event.keyCode == 51 || event.keyCode == 117 {
                return Self.isTrashShortcut(event) && self.hasFileFocus ? event : nil
            }
            if self.viewMode == .single, self.window?.firstResponder === self.canvas { return event }
            return self.handleKey(event) ? nil : event
        }
    }

    private var lastActivationCheck: CFTimeInterval = 0

    @objc private func applicationActivated() {
        // 切回应用时核实一次当前目录：走目录 mtime 的 stat，不吃保鲜期那条"零 I/O 给缓存"的捷径。
        // 网络卷几秒内反复切窗口不重复触发，避免无谓的 SMB 往返。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, self.window?.isKeyWindow == true else { return }
            let now = CACurrentMediaTime()
            if self.session.volume == .network, now - self.lastActivationCheck < 5.0 { return }
            self.lastActivationCheck = now
            self.session.refresh(trustingCache: false)
        }
    }

    /// 文件任务可能在别的目录进行。等它结束后仍要处理当前目录的外部写入。
    private var pendingWatchRefresh: URL?

    private func watchedDirectoryChanged() {
        guard let folder = session.directory, folder == directoryWatcher.watched else { return }
        guard fileOperations.hasPendingWrites else { session.directoryDidChange(); return }
        // Delay the scan, not the invalidation. Navigating away can legitimately
        // cancel the idle callback, but returning must not reuse the old snapshot.
        session.invalidateWatchedListing()
        guard pendingWatchRefresh != folder else { return }
        pendingWatchRefresh = folder
        fileOperations.notifyWhenIdle { [weak self] in
            guard let self, self.pendingWatchRefresh == folder else { return }
            self.pendingWatchRefresh = nil
            guard self.session.directory == folder, self.directoryWatcher.watched == folder else { return }
            self.session.directoryDidChange()
        }
    }

    /// 插上、拔掉或改名一块盘：侧栏的卷列表立刻跟上；正在看的目录若就在这块盘上，跟着说清楚。
    ///
    /// 以前侧栏只在“打开某个目录”时重建，所以新挂载的盘要等你随手点开一个文件夹才出现，
    /// 拔掉的盘还留在那儿。挂载通知是系统推的，没有任何目录扫描。
    @objc private func librariesChanged() {
        let store = SSHLibraryStore.shared
        func obsolete(_ url: URL) -> Bool { url.isSSHLibrary && store.library(for: url) == nil }
        backHistory.removeAll(where: obsolete)
        forwardHistory.removeAll(where: obsolete)
        sshActions.revalidate()
        refreshSSHCommands()
        sidebar.reloadLibraries()
        guard let folder = session.directory, folder.isSSHLibrary else { return }
        if obsolete(folder) {
            if viewMode == .single { dismissDetail(animated: false) }
            transition?.finish()
            session.closeLibrary()
            gridController.cancelPendingWorkForNavigation()
            inspector.cancelPendingReads()
            pathControl.showDirectory(nil)
        } else {
            pathControl.showDirectory(folder)
            if viewMode != .single { window?.title = folder.browserFolderName }
            if store.needsLiveFolder(folder) { session.refresh(trustingCache: false, forceRescan: true) }
        }
    }

    @objc private func volumesChanged(_ notification: Notification) {
        sidebar.reload()
        guard let folder = session.directory, folder.isFileURL else { return }
        let volume = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
        // `realpath` 与挂载路径存活检查放到后台队列，绝不在主线程碰可能正处于掉线边缘的挂载点。
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            if let volume {
                let volumePath = volume.canonicalFilePath
                let folderPath = folder.canonicalFilePath
                guard volumePath == "/" || folderPath == volumePath || folderPath.hasPrefix(volumePath + "/") else { return }
            }
            let exists = FileManager.default.fileExists(atPath: folder.path)
            DispatchQueue.main.async {
                guard let self, self.session.directory == folder else { return }
                if exists {
                    self.directoryWatcher.watch(folder)
                } else {
                    self.directoryWatcher.stop()
                }
                self.session.refresh(trustingCache: false)
            }
        }
    }

    // MARK: - View modes

    private func install(_ controller: NSViewController) {
        guard installed !== controller else { return }
        cancelGestures()
        // The directory stays mounted while detail is open. It keeps its
        // exact viewport, but none of its background schedulers run.
        if controller !== singleController { installed?.view.removeFromSuperview() }
        if controller.view.superview === contentHost {
            controller.view.isHidden = false
            installed = controller
            return
        }
        let view = controller.view
        view.isHidden = false
        view.translatesAutoresizingMaskIntoConstraints = false
        contentHost.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: contentHost.topAnchor),
            view.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
            view.bottomAnchor.constraint(equalTo: controller === singleController ? contentHost.bottomAnchor : statusSeparator.topAnchor)
        ])
        installed = controller
    }

    private func activate(_ mode: ViewMode) {
        switch mode {
        case .list:
            install(listController)
            listController.updateFiles()
        case .grid:
            install(gridController)
            gridController.updateFiles()
        case .single:
            install(singleController)
        }
        updateActivity()
        // Selection refreshes must not steal focus from search or mouse tracking.
    }

    private func updateActivity() {
        listController.setLoadingAllowed(installed === listController && cachePurges == 0)
        gridController.setLoadingAllowed(installed === gridController && cachePurges == 0)
        singleController.setThumbnailsAllowed(installed === singleController)
    }

    @objc func setViewMode(_ sender: Any?) {
        let mode: ViewMode
        guard viewMode != .single else { return }
        if let number = (sender as? NSMenuItem)?.representedObject as? Int, let value = ViewMode(rawValue: number) {
            mode = value
        } else if let control = sender as? NSSegmentedControl,
                  let value = ViewMode(rawValue: control.selectedSegment) {
            mode = value
        } else {
            mode = viewMode
        }
        guard ViewMode.browsingModes.contains(mode) else { return }
        switchMode(mode)
        focusContent()
    }

    /// The toolbar's view switcher is the only place the current mode is shown, so every path
    /// that changes the mode goes through here instead of each one poking a control.
    private func syncModeSelection() {
        segmentedControl(.viewMode)?.selectedSegment = browseMode.rawValue
        syncZoomSelection()
        syncGridStyleSelection()
    }

    // 模式变化只更新状态，工具栏不挪位。
    private var zoomLabels: [String] {
        viewMode == .single ? [L("缩小照片"), L("放大照片")] : [L("缩小缩略图"), L("放大缩略图")]
    }

    func syncZoomSelection() {
        guard let control = segmentedControl(.zoomLevel) else { return }
        for (index, title) in zoomLabels.enumerated() {
            control.setToolTip(title, forSegment: index)
            control.image(forSegment: index)?.accessibilityDescription = title
            toolbarItem(.zoomLevel)?.menuFormRepresentation?.submenu?.item(at: index)?.title = title
        }
        switch viewMode {
        case .grid:
            control.isEnabled = true
            control.setEnabled(gridController.zoom.rawValue > 0, forSegment: 0)
            control.setEnabled(gridController.zoom.rawValue < GridZoom.allCases.count - 1, forSegment: 1)
        case .single:
            control.isEnabled = true
            control.setEnabled(canvas.zoom > 1.001, forSegment: 0)
            control.setEnabled(canvas.zoom < canvas.maximumZoom - 0.01, forSegment: 1)
        case .list:
            control.isEnabled = false
        }
    }

    func syncGridStyleSelection() {
        guard let control = segmentedControl(.gridStyle) else { return }
        control.isEnabled = (viewMode == .grid)
        control.selectedSegment = gridController.style.rawValue
    }

    private func makeStyleControl() -> NSSegmentedControl {
        let styleControl = NSSegmentedControl()
        styleControl.segmentCount = GridStyle.allCases.count
        for (index, style) in GridStyle.allCases.enumerated() {
            styleControl.setImage(toolbarSymbol(style.symbol, label: style.title), forSegment: index)
            styleControl.setToolTip(style.title, forSegment: index)
        }
        styleControl.trackingMode = .selectOne
        styleControl.segmentStyle = .automatic
        if #available(macOS 27.0, *) { styleControl.role = .tabs }
        styleControl.selectedSegment = gridController.style.rawValue
        styleControl.target = self
        styleControl.action = #selector(styleSegmentPressed(_:))
        return styleControl
    }

    @objc private func styleSegmentPressed(_ sender: Any) {
        let index = (sender as? NSSegmentedControl)?.selectedSegment ?? (sender as? NSMenuItem)?.tag
        guard let index, let style = GridStyle(rawValue: index) else { return }
        gridController.setStyle(style)
        syncGridStyleSelection()
    }

    /// AppKit builds toolbar items on demand, so state is looked up by identifier rather than
    /// cached: a cached reference goes stale the moment the toolbar is rebuilt or customized.
    private func toolbarItem(_ identifier: NSToolbarItem.Identifier) -> NSToolbarItem? {
        window?.toolbar?.items.first { $0.itemIdentifier == identifier }
    }

    private func segmentedControl(_ identifier: NSToolbarItem.Identifier) -> NSSegmentedControl? {
        (toolbarItem(identifier) as? GlassToolbarItem)?.control
    }

    // MARK: - Session glue

    func open(_ folder: URL) {
        let folder = folder.browsingDirectoryURL
        guard folder.isFileURL || (folder.sshRelativePath != nil && SSHLibraryStore.shared.library(for: folder) != nil) else {
            setStatus(SSHLibraryError.removed.localizedDescription, .error)
            return
        }
        if viewMode == .single, session.directory != nil {
            dismissDetail(animated: false)
        }
        transition?.finish()
        recordNavigation(from: session.directory, to: folder)
        loadFolder(folder)
    }

    private func recordNavigation(from previous: URL?, to folder: URL) {
        if let previous, previous.browsingPath != folder.browsingPath {
            backHistory.append(previous)
            forwardHistory.removeAll()
        }
    }

    private func loadFolder(_ folder: URL) {
        AppDelegate.cancelPendingOpen()
        pendingWatchRefresh = nil
        selectionBeforePreview = nil
        if session.directory?.browsingPath != folder.browsingPath {
            gridController.cancelPendingWorkForNavigation()
            searchField.stringValue = ""
            session.searchText = ""
        }
        if !AppDelegate.isRunningTests {
            AppPreferences.lastOpenedDirectoryPath = folder.browsingPath
        }
        sidebar.selectDirectory(folder)
        // 只盯这一个目录；换目录时旧的监听随之停掉。
        directoryWatcher.watch(folder)
        statusKind = .opening
        session.load(folder)
        if session.isLoading {
            setStatus(L("正在打开 %@…", folder.browserFolderName), .opening)
        }
        focusContent()
    }

    private var canGoBack: Bool { viewMode == .single || !backHistory.isEmpty }
    private var canGoForward: Bool { viewMode != .single && !forwardHistory.isEmpty }

    @objc func goBack() {
        if viewMode == .single {
            switchMode(browseMode)
            focusContent()
            return
        }
        guard let folder = backHistory.popLast() else { return }
        if let current = session.directory { forwardHistory.append(current) }
        switchMode(browseMode)
        loadFolder(folder)
    }

    @objc func goForward() {
        guard canGoForward, let folder = forwardHistory.popLast() else { return }
        if let current = session.directory { backHistory.append(current) }
        switchMode(browseMode)
        loadFolder(folder)
    }

    private func handleMouseSideNavigation(_ direction: Int) {
        if direction < 0 { goBack() }
        if direction > 0 { goForward() }
    }

    private func focusContent() {
        switch viewMode {
        case .single: window?.makeFirstResponder(canvas)
        case .list: window?.makeFirstResponder(listController.table)
        case .grid: window?.makeFirstResponder(gridController.collection)
        }
    }

    @objc func openFolder() {
        if session.browsingSuspended { showMainWindow() }
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.title = L("选择文件夹")
        panel.prompt = L("打开")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            if response == .OK, let url = panel.url { self.switchMode(self.browseMode); self.open(url) }
            self.focusContent()
        }
    }

    @objc func reloadFolder() {
        pendingWatchRefresh = nil
        singleController.preparePlaybackRetry()
        session.reloadFromDisk()
    }

    private var isRefreshingCache = false

    @objc func hardRefreshFolder() {
        guard let directory = session.directory, let window, !isRefreshingCache else { return }
        isRefreshingCache = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak window] in
            let stats = ThumbnailCache.shared.cachedSubtree(of: directory)
            DispatchQueue.main.async {
                guard let self else { return }
                self.isRefreshingCache = false
                guard let window, self.session.directory == directory, window.attachedSheet == nil else { return }
                let alert = NSAlert()
                alert.messageText = L("重建「%@」的缓存？", directory.browserFolderName)
                let size = stats.bytes > 0 ? " (\(Self.byteText(stats.bytes)))" : ""
                alert.informativeText = L("将清除此文件夹及其子文件夹的缩略图与拍摄信息缓存%@和目录清单，再重新读取。原文件不受影响。", size)
                alert.beginConfirmation(for: window, action: L("清除并重建"), destructive: true) { [weak self] confirmed in
                    if confirmed { self?.performHardRefresh(directory) }
                }
            }
        }
    }

    // A settings clear and a menu rebuild can overlap. Do not wake either
    // scheduler until the last asynchronous disk transaction has finished.
    private var cachePurges = 0

    func beginPreviewPurge() {
        cachePurges += 1
        gridController.setLoadingAllowed(false)
        listController.setLoadingAllowed(false)
        clearCachedPreviews()
    }

    func endPreviewPurge(rebuild: Bool = false) {
        precondition(cachePurges > 0)
        cachePurges -= 1
        guard cachePurges == 0 else { return }
        // Discard any new cache references acquired while SQLite was busy.
        clearCachedPreviews()
        guard !session.browsingSuspended else { return }
        if gridController.isViewLoaded { gridController.forgetRenderedThumbnails() }
        if !rebuild { gridController.deferBackgroundWarmup() }
        refreshUI()
    }

    private func clearCachedPreviews() {
        recentDetail = nil
        session.photoCatalog.cancelInspection()
        ThumbnailMemoryStore.shared.removeAll()
        VideoPosterStore.shared.removeAll()
        MetadataStore.shared.clear()
        gridController.clearCachedPreviews()
        listController.clearCachedPreviews()
        singleController.clearCachedPreviews()
        inspector.invalidateCachedContent()
    }

    func performHardRefresh(_ directory: URL) {
        isRefreshingCache = true
        let active = session.directory == directory
        if active { beginPreviewPurge() }
        setStatus(L("正在清理缓存…"), .busy)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let removed = ThumbnailCache.shared.purgeSubtree(of: directory)
            let indexes = DirectoryIndexCache.shared.purgeSubtree(of: directory)
            DispatchQueue.main.async {
                guard let self else { return }
                self.isRefreshingCache = false
                if active { self.endPreviewPurge(rebuild: true) }
                if self.session.directory == directory {
                    self.reloadFolder()
                }
                if let error = (removed.failures + indexes.failures).first {
                    self.setStatus(L("部分缓存清理失败：%@", error), .error)
                } else if self.session.directory != directory {
                    self.setStatus(L("已清理「%@」的缓存", directory.browserFolderName))
                }
            }
        }
    }

    private static func byteText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .binary)
    }

    @objc func openSettings() {
        SettingsWindowController.shared.show(browser: self)
    }

    @objc func showOnboarding() {
        SettingsWindowController.shared.showOnboarding()
    }

    @objc func goUp() {
        guard let current = session.directory else { return }
        guard !current.isSSHLibrary || current.sshRelativePath?.isEmpty == false else { return }
        let parent = current.deletingLastPathComponent()
        guard parent.path != current.path, parent.path != "/" || current.path != "/" else { return }
        switchMode(browseMode)
        open(parent)
    }

    private func canPreview(_ item: MediaItem) -> Bool {
        item.isPhoto || item.isNativelyPlayableVideo || (item.url.isFileURL && !item.isDirectory && item.kind == .audio)
    }

    /// Double-click and Open use the same entry. Only explicit Open With or a
    /// type without a built-in viewer should launch another application.
    func activateItem(_ item: MediaItem, restoring group: IndexSet? = nil) {
        guard let index = session.index(of: item.url), session.item(at: index) == item else { return }
        if item.isDirectory {
            open(item.url)
        } else if canPreview(item) {
            presentDetail(at: index, restoring: group)
        } else if item.url.isFileURL {
            NSWorkspace.shared.open(item.url)
        } else {
            let message = item.kind == .video ? L("无法播放 .%@ 视频", item.url.pathExtension) : L("不支持预览此文件")
            setStatus(message, .notice)
        }
    }

    @objc func openSelection() { openItem() }

    @objc func openItem() {
        guard viewMode != .single, let current = session.current else { return }
        if session.selection.count == 1 {
            activateItem(current)
        } else if let index = session.selection.first(where: { session.item(at: $0).map(canPreview) == true }) {
            presentDetail(at: index)
        } else {
            showQuickLook()
        }
    }

    /// 打开方式：某个具体应用。应用列表由 `NSWorkspace` 给出，这里只负责启动。
    @objc func openWithApplication(_ sender: NSMenuItem) {
        guard let application = sender.representedObject as? URL else { return }
        open(urls: session.selectedItems.map(\.url), with: application)
    }

    /// 打开方式 →「其他…」：用系统的选择面板挑一个应用（app 包本身就是目录，交给 `NSOpenPanel`）。
    @objc func openWithOtherApplication() {
        guard !isSSHLocation else { return }
        let urls = session.selectedItems.map(\.url)
        guard !urls.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = L("选择用来打开所选项目的应用")
        panel.prompt = L("打开")
        panel.begin { [weak self] response in
            guard response == .OK, let application = panel.url else { return }
            self?.open(urls: urls, with: application)
        }
    }

    private func open(urls: [URL], with application: URL) {
        guard !isSSHLocation, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return }
        NSWorkspace.shared.open(urls, withApplicationAt: application,
                                configuration: NSWorkspace.OpenConfiguration()) { [weak self] _, error in
            guard let error else { return }
            DispatchQueue.main.async {
                self?.setStatus(L("无法用所选应用打开：%@", error.localizedDescription), .error)
            }
        }
    }

    // MARK: - 自己的文件操作（剪切／拷贝／粘贴／删除）

    private struct FileBatch {
        enum Kind { case transfer, trash, rename, createFolder }
        let verb: String
        let kind: Kind
        var changes: [FileOperations.Reversal]
    }

    /// 和文本编辑器分开；历史只活在当前窗口内，不把已删除的路径写入偏好设置。
    private var undoBatches: [FileBatch] = []
    private var redoBatches: [FileBatch] = []

    private func recordFileOperation(kind: FileBatch.Kind, verb: String, changes: [FileOperations.Reversal]) {
        redoBatches.removeAll()
        guard !changes.isEmpty else { return }
        undoBatches.append(FileBatch(verb: verb, kind: kind, changes: changes))
        if undoBatches.count > 20 { undoBatches.removeFirst() }
    }

    @objc func undoFileOperation() {
        if let editor = activeTextEditor {
            if editor.isEditable, editor.undoManager?.canUndo == true { editor.undoManager?.undo() }
            return
        }
        guard hasFileFocus else { return }
        replayFileOperation(redo: false)
    }

    @objc func redoFileOperation() {
        if let editor = activeTextEditor {
            if editor.isEditable, editor.undoManager?.canRedo == true { editor.undoManager?.redo() }
            return
        }
        guard hasFileFocus else { return }
        replayFileOperation(redo: true)
    }

    @objc func putBackLastTrash() {
        if isSSHLocation {
            guard canUseFileMenu, activeTextEditor == nil, sshHistory(false)?.isTrash == true else { return }
            sshReplay(redo: false)
            return
        }
        guard canUseFileMenu, activeTextEditor == nil, undoBatches.last?.kind == .trash else { return }
        replayFileOperation(redo: false)
    }

    private func replayFileOperation(redo: Bool) {
        if isSSHLocation { sshReplay(redo: redo); return }
        guard canStartFileWrite, let batch = redo ? redoBatches.last : undoBatches.last else { return }
        let verb = redo ? L("重做%@", batch.verb) : (batch.kind == .trash ? L("放回") : L("撤销%@", batch.verb))
        let progress = redo ? L("正在重做") : L("正在撤销")
        setStatus(progress, .busy)
        fileOperations.reverse(batch.changes, progress: { [weak self] text in
            if self?.statusKind != .cancelling { self?.setStatus(progress + " " + text, .busy) }
        }, completion: { [weak self] result in
            guard let self else { return }
            // 失败或取消的项目原样留下，避免重试时撤销了更早的一批。
            if !result.done.isEmpty {
                let done = Set(result.done)
                var remaining = batch
                remaining.changes.removeAll { done.contains($0.source) }
                let inverse = FileBatch(verb: batch.verb, kind: batch.kind, changes: result.reversals)
                if redo {
                    self.redoBatches.removeLast()
                    if !remaining.changes.isEmpty { self.redoBatches.append(remaining) }
                    self.undoBatches.append(inverse)
                } else {
                    self.undoBatches.removeLast()
                    if !remaining.changes.isEmpty { self.undoBatches.append(remaining) }
                    self.redoBatches.append(inverse)
                }
            }
            let childChanged = self.invalidateChangedSubfolders(result)
            if let current = self.session.directory?.browsingPath,
               batch.changes.contains(where: {
                   $0.source.deletingLastPathComponent().browsingPath == current ||
                   $0.destination?.deletingLastPathComponent().browsingPath == current
               }) {
                switch batch.kind {
                case .trash, .createFolder:
                    self.applyDeletion(result.done)
                case .rename:
                    if let inverse = result.reversals.first {
                        self.selectionBeforePreview?.selection.followRename(inverse)
                        self.session.followRename(inverse)
                    }
                case .transfer: self.session.forget(result.done)
                }
                self.reloadFolder()
            } else if childChanged {
                self.reloadFolder()
            }
            self.setStatus(result.summary(verb: verb), result.failed.isEmpty ? .notice : .error)
        })
    }

    var isSSHLocation: Bool { session.directory?.isSSHLibrary == true }
    var isReadOnlyLibrary: Bool { isSSHLocation && !allowsSSHOrganization }

    private var canStartFileWrite: Bool {
        !isSSHLocation && !session.waitingForNetworkMount && !fileOperations.hasPendingWrites
    }

    var canAcceptFileDrop: Bool {
        (canStartFileWrite || canOrganizeSSH) && window?.attachedSheet == nil && viewMode != .single &&
            !transitioningMode && !session.browsingSuspended && !session.isLoading
    }

    @objc func moveFocusedSelectionToTrash() {
        guard hasFileFocus, canStartFileWrite || canOrganizeSSH else { return }
        if let event = NSApp.currentEvent, event.type == .keyDown,
           !Self.isTrashShortcut(event) { return }
        moveToTrash()
    }

    @objc func cutFocusedSelection() {
        if let editor = activeTextEditor { editor.cut(nil); return }
        guard hasFileFocus else { return }
        cutSelection()
    }

    @objc func copyFocusedSelection() {
        if let editor = activeTextEditor { editor.copy(nil); return }
        guard hasFileFocus else { return }
        copySelection()
    }

    /// 剪切：进自己的文件剪贴板（同时在系统剪贴板里放一份文件 URL，别的 App 也能粘）。
    @objc func cutSelection() {
        if isSSHLocation { sshCopySelection(cut: true); return }
        guard canUseFileMenu, !isReadOnlyLibrary else { return }
        let items = session.selectedItems
        guard !items.isEmpty else { return }
        guard fileClipboard.cut(items: items) else {
            setStatus(L("无法写入剪贴板"), .error)
            return
        }
        setStatus(L("已剪切 %@ 项，粘贴后移动", String(items.count)))
    }

    /// 编辑菜单的 ⌘V：文本框里粘文字，否则粘文件。
    @objc func pasteSelection() {
        if let editor = activeTextEditor { editor.paste(nil); return }
        guard hasFileFocus else { return }
        paste(move: false)
    }

    @objc func moveFocusedPastedItems() {
        guard hasFileFocus else { return }
        paste(move: true)
    }

    /// Capture both the menu's destination and the clipboard owner. A stale folder
    /// command must never fall back to pasting into the directory behind it.
    struct PasteContext {
        let parent: URL
        let folder: MediaItem?
        let changeCount: Int
    }

    func pasteContext(for folder: MediaItem?) -> PasteContext? {
        guard let parent = session.directory,
              parent.isSSHLibrary ? sshClipboard != nil : !fileClipboard.isEmpty else { return nil }
        return PasteContext(parent: parent, folder: folder, changeCount: fileClipboard.changeCount)
    }

    private func validPasteContext(_ sender: NSMenuItem) -> PasteContext? {
        guard let context = sender.representedObject as? PasteContext,
              context.parent == session.directory, fileClipboard.changeCount == context.changeCount,
              canUseFileMenu, canStartFileWrite || (canOrganizeSSH && sshClipboard != nil) else { return nil }
        if let folder = context.folder {
            guard canAcceptFileDrop, folder.isDirectory, session.selection.count == 1,
                  session.current == folder,
                  folder.url.deletingLastPathComponent().browsingPath == context.parent.browsingPath else { return nil }
        }
        return context
    }

    @objc func pasteItems(_ sender: NSMenuItem) { paste(move: false, sender: sender) }
    @objc func movePastedItems(_ sender: NSMenuItem) { paste(move: true, sender: sender) }

    private func paste(move: Bool, sender: NSMenuItem? = nil) {
        guard let parent = session.directory, canUseFileMenu else { return }
        let context = sender.flatMap(validPasteContext)
        guard sender == nil || context != nil else { return }
        if parent.isSSHLibrary { sshPaste(move: move, context: context); return }
        guard canStartFileWrite else { return }
        let pending = fileClipboard.pending
        if let context, context.changeCount != pending.changeCount { return }
        let directory = context?.folder?.url ?? parent
        let moving = move || pending.move
        let destination = directory.browsingPath
        let urls = pending.urls.filter {
            !moving || $0.deletingLastPathComponent().browsingPath != destination
        }
        guard !urls.isEmpty else { setStatus(L("没有可粘贴的项目")); return }
        let changeCount = pending.changeCount
        runFileJob(.transfer(destination: directory, move: moving), urls: urls, expectedItems: pending.items,
                   expectedDestination: context?.folder, verb: moving ? L("移动") : L("拷贝")) { outcome in
            if moving { self.fileClipboard.didMove(outcome.done, from: changeCount) }
        }
    }

    /// One publication point for successful deletion, Put Back and redo.
    /// The user may have advanced or changed views while the disk was busy.
    func applyDeletion(_ removed: [URL]) {
        guard !removed.isEmpty else { return }
        let replacing = viewMode == .single && session.currentURL.map(removed.contains) == true
        session.forget(removed)
        if replacing, viewMode == .single, memoryPressureLevel == .normal {
            singleController.revealAfterRemoval()
        }
    }

    /// 子文件夹内发生写入不一定改变父目录的 mtime。同步更新拼贴与目录时间，
    /// 否则紧接着对该子文件夹的操作也会因版本核对失败而被拒绝。
    private func invalidateChangedSubfolders(_ outcome: FileOperations.Outcome) -> Bool {
        guard let current = session.directory?.browsingPath else { return false }
        let children = outcome.affectedDirectories.filter {
            $0.path != current && $0.deletingLastPathComponent().path == current
        }
        guard !children.isEmpty else { return false }
        gridController.invalidateFolderPreviews(children)
        return true
    }

    private func runFileJob(_ job: FileOperations.Job, urls: [URL], expectedItems: [MediaItem],
                            expectedDestination: MediaItem? = nil, verb: String,
                            completion: ((FileOperations.Outcome) -> Void)? = nil) {
        guard !urls.isEmpty, canStartFileWrite else { return }
        fileOperations.run(job, urls: urls, expectedItems: expectedItems,
                           expectedDestination: expectedDestination, progress: { [weak self] text in
            if self?.statusKind != .cancelling { self?.setStatus(text, .busy) }
        }, completion: { [weak self] outcome in
            defer { completion?(outcome) }
            guard let self else { return }
            let current = self.session.directory?.browsingPath
            let sourceVisible = urls.contains { $0.deletingLastPathComponent().browsingPath == current }
            // Capture before successful removals change the selection. Never
            // offer to delete the file that moved into a vacated slot.
            let offerDeletion = !outcome.withoutTrash.isEmpty && !outcome.cancelled &&
                !outcome.partialChanges && sourceVisible && self.deletionItems == expectedItems &&
                self.canUseFileMenu && self.window?.isVisible == true && !self.session.browsingSuspended
            let childChanged = self.invalidateChangedSubfolders(outcome)
            if !outcome.done.isEmpty || outcome.partialChanges {
                let kind: FileBatch.Kind
                if case .trash = job { kind = .trash } else { kind = .transfer }
                self.recordFileOperation(kind: kind, verb: verb, changes: outcome.reversals)
            }
            switch job {
            case .transfer(let destination, let move):
                if destination.browsingPath == current || (move && sourceVisible) || childChanged {
                    self.reloadFolder()
                }
            case .trash, .delete:
                if sourceVisible { self.applyDeletion(outcome.done) }
                if sourceVisible || childChanged { self.reloadFolder() }
            case .reverse:
                break // 撤销和重做由 replayFileOperation 更新两侧目录
            }
            if case .transfer(let destination, _) = job, !outcome.done.isEmpty {
                let summary = outcome.summary(verb: verb)
                self.setStatus(summary + " → " + destination.lastPathComponent,
                               outcome.failed.isEmpty ? .notice : .error)
                self.statusLabel.toolTip = summary + "\n" + destination.path
            } else if case .trash = job, !outcome.done.isEmpty, !outcome.cancelled, outcome.failed.isEmpty {
                self.setStatus(L("已移到废纸篓 %@ 项，可按 ⌘Z 放回", String(outcome.done.count)))
            } else {
                self.setStatus(outcome.summary(verb: verb), outcome.failed.isEmpty ? .notice : .error)
            }
            if offerDeletion {
                self.askToDelete(outcome.withoutTrash.map(\.item), afterTrash: outcome)
            }
        })
    }

    /// 右键与菜单「快速查看」共用系统 Quick Look 面板。
    @objc func showQuickLook() {
        QuickLookPresenter.shared.show(browser: self)
    }

    /// 右键「显示简介」与菜单「文件 → 显示简介」：支持单文件、文件夹、多选汇总及修改该文件类型的默认打开应用。
    @objc func showFileInfo() {
        guard !isSSHLocation else { return }
        let selected = session.selectedItems
        if !selected.isEmpty {
            FileInfoWindowController.shared.show(items: selected, directory: session.directory, browser: self)
        } else if let directory = session.directory {
            FileInfoWindowController.shared.showCurrentDirectory(
                directory, items: session.unfilteredItems, volume: session.volume, browser: self)
        }
    }

    /// 空白处右键「显示简介」：查看当前打开文件夹本身的简介。
    @objc func showCurrentFolderInfo() {
        guard let directory = session.directory, directory.isFileURL else { return }
        FileInfoWindowController.shared.showCurrentDirectory(
            directory, items: session.unfilteredItems, volume: session.volume, browser: self)
    }

    private func performDirectoryAction(_ action: FolderAddressBar.DirectoryAction, folder: URL) {
        switch action {
        case .copyPath:
            pathPasteboard.clearContents()
            let copied = pathPasteboard.setString(folder.libraryPath, forType: .string)
            setStatus(copied ? L("已拷贝 %@ 条路径", "1") : L("无法写入剪贴板"))
        case .info:
            guard folder.isFileURL else { return }
            if session.directory == folder { showCurrentFolderInfo() }
            else {
                // An ancestor may be on a different mount. Use the cached mount table, not a stat.
                let network = session.containsNetworkFolder([folder])
                FileInfoWindowController.shared.showCurrentDirectory(
                    folder, items: nil, volume: network ? .network : .local, browser: self)
            }
        case .revealInParent:
            guard folder.path != "/" else { return }
            AppDelegate.cancelPendingOpen()
            setStatus(L("正在检查路径…"), .opening)
            openCheckedFolder(previous: session.directory, selectingFolder: folder) {
                folder.deletingLastPathComponent()
            }
        case .finder:
            FinderReveal.show { [folder] }
        case .terminal:
            guard folder.isFileURL else { return }
            // Hand Terminal a directory URL. Never turn the user's path into a shell command.
            let original = session.directory
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let result = Result {
                    try MediaEnumerator.verifyReadableDirectory(folder)
                    guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal")
                    else { throw CocoaError(.fileNoSuchFile) }
                    return app
                }
                DispatchQueue.main.async {
                    guard let self, self.session.directory == original, self.window?.isVisible == true else { return }
                    switch result {
                    case .failure(let error):
                        self.setStatus(L("无法在终端中打开：%@", error.localizedDescription), .error)
                    case .success(let app):
                        self.openTerminalDirectory(folder, app) { [weak self] error in
                            guard let error else { return }
                            DispatchQueue.main.async {
                                guard self?.session.directory == original else { return }
                                self?.setStatus(L("无法在终端中打开：%@", error.localizedDescription), .error)
                            }
                        }
                    }
                }
            }
        }
    }

    func reportStatusFromAuxiliaryWindow(_ text: String) {
        setStatus(text)
    }

    @objc func revealInFinder() {
        guard !isSSHLocation else { return }
        let items = session.items, rows = session.selection
        guard !rows.isEmpty else { return }
        FinderReveal.show { rows.compactMap { items.indices.contains($0) ? items[$0].url : nil } }
    }

    /// 先尝试移入同卷废纸篓。仅明确无可用废纸篓的项目可以另行请求确认。
    @objc func moveToTrash() {
        if isSSHLocation { sshTrashSelection(); return }
        guard canUseFileMenu, canStartFileWrite else { return }
        let targets = deletionItems
        runFileJob(.trash, urls: targets.map(\.url), expectedItems: targets, verb: L("移到废纸篓"))
    }

    var deletionTargets: [URL] { deletionItems.map(\.url) }

    private var deletionItems: [MediaItem] {
        guard !isReadOnlyLibrary else { return [] }
        if viewMode == .single {
            guard let item = session.current, !item.isDirectory else { return [] }
            return [item]
        }
        return session.selectedItems
    }

    @objc func deletePermanently() {
        guard canUseFileMenu, canStartFileWrite else { return }
        askToDelete(deletionItems)
    }

    private func askToDelete(_ targets: [MediaItem], afterTrash: FileOperations.Outcome? = nil) {
        let urls = targets.map(\.url)
        guard let window, window.attachedSheet == nil, !urls.isEmpty else { return }
        let directory = session.directory
        let alert = NSAlert()
        if targets.count == 1, targets[0].isDirectory {
            alert.messageText = L("永久删除文件夹「%@」？", targets[0].name)
        } else {
            let target = urls.count == 1 ? L("「%@」", urls[0].lastPathComponent) : L("这 %@ 项", String(urls.count))
            alert.messageText = L("永久删除%@？", target)
        }
        var warning = afterTrash == nil ? L("不会移到废纸篓。删除后无法恢复。") :
            L("此位置没有可用的废纸篓。删除后无法恢复。")
        if targets.contains(where: \.isDirectory) {
            warning = L("所选文件夹中的所有内容都会一并删除，包括子文件夹和隐藏文件。") + "\n" + warning
        }
        if let afterTrash {
            if !afterTrash.done.isEmpty {
                warning += "\n" + L("已移到废纸篓 %@ 项，可按 ⌘Z 放回", String(afterTrash.done.count))
            }
            let otherFailures = afterTrash.failed.count - targets.count
            if otherFailures > 0 {
                warning += "\n" + L("另有 %@ 项操作失败，不会永久删除。", String(otherFailures))
            }
            if targets.count > 1 {
                warning += "\n\n" + targets.prefix(5).map(\.name).joined(separator: "\n")
                if targets.count > 5 { warning += "\n…" }
            }
        }
        alert.informativeText = warning
        alert.alertStyle = .warning
        alert.beginConfirmation(for: window, action: L("永久删除"), destructive: true) { [weak self] confirmed in
            guard confirmed, let self, self.session.directory == directory,
                  self.window?.isVisible == true, !self.session.browsingSuspended else { return }
            self.runFileJob(.delete(afterTrashFailure: afterTrash?.withoutTrash), urls: urls,
                            expectedItems: targets, verb: L("删除"))
        }
    }

    @objc func renameSelection() {
        if isSSHLocation { sshRename(); return }
        guard canUseFileMenu, canStartFileWrite, session.selection.count == 1,
              let item = session.current, let window else { return }
        requestName(in: window, renaming: item) { [weak self] name in
            self?.session.renameInBackground(item, to: name)
        }
    }

    @objc func newFolder() {
        if isSSHLocation { sshCreateFolder(); return }
        guard canUseFileMenu, canStartFileWrite, let directory = session.directory, let window else { return }
        requestName(in: window, renaming: nil) { [weak self] name in
            self?.session.createFolderInBackground(named: name, in: directory)
        }
    }

    func requestName(in window: NSWindow, renaming item: MediaItem?, commit: @escaping (String) -> Void) {
        let alert = NSAlert()
        let name = item?.name ?? L("未命名文件夹")
        let stem = item?.isDirectory == false ? (name as NSString).deletingPathExtension : name
        alert.messageText = item == nil ? L("新建文件夹") : L("重命名")
        if item != nil { alert.informativeText = name }
        alert.addButton(withTitle: item == nil ? L("创建") : L("重命名"))
        alert.addButton(withTitle: L("取消"))
        let field = BrowserTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.stringValue = name
        field.usesSingleLineMode = true
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak window] response in
            guard response == .alertFirstButtonReturn else { return }
            let proposed = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let window else { return }
            let warning: String?
            if self.isSSHLocation, proposed.hasPrefix(".") {
                self.setStatus(SSHOrganizeError.invalid.localizedDescription, .error)
                return
            }
            if proposed.hasPrefix("."), proposed != ".", proposed != ".." {
                warning = L("名称以点开头，文件或文件夹将不再显示在浏览列表中。")
            } else if let item, !item.isDirectory, !item.url.pathExtension.isEmpty, !proposed.isEmpty,
                      (proposed as NSString).pathExtension.caseInsensitiveCompare(item.url.pathExtension) != .orderedSame {
                warning = L("更改或移除扩展名不会转换文件格式，可能导致文件无法正常打开。")
            } else { warning = nil }
            guard let warning else { commit(proposed); return }
            let confirm = NSAlert()
            confirm.alertStyle = .warning
            confirm.messageText = L("使用名称「%@」？", proposed)
            confirm.informativeText = warning
            confirm.beginConfirmation(for: window, action: item == nil ? L("创建") : L("重命名")) { confirmed in
                if confirmed { commit(proposed) }
            }
        }
        // Match Finder: entering a new base name leaves the suffix intact. Text
        // ranges are UTF-16 even when the name contains emoji or combining marks.
        alert.window.makeFirstResponder(field)
        (field.currentEditor() as? NSTextView)?.setSelectedRange(NSRange(location: 0, length: (stem as NSString).length))
    }

    private var copyPathsID = 0

    @objc func copyFilePaths() {
        copyPaths(session.selectedItems.map(\.url))
    }

    func copyPaths(_ urls: [URL], fromInfo: Bool = false) {
        guard !urls.isEmpty else { return }
        copyPathsID &+= 1
        let id = copyPathsID, count = urls.count
        let pasteboard = pathPasteboard
        let version = pasteboard.changeCount
        let finish: (String) -> Void = { [weak self] text in
            guard let self, self.copyPathsID == id else { return }
            guard pasteboard.changeCount == version else { self.setStatus(L("剪贴板已更改，未复制")); return }
            pasteboard.clearContents()
            guard pasteboard.setString(text, forType: .string) else {
                self.setStatus(L("无法写入剪贴板"), .error)
                return
            }
            self.setStatus(fromInfo ? L("已复制路径") : L("已拷贝 %@ 条路径", String(count)))
        }
        if count <= 1024 { finish(urls.map(\.libraryPath).joined(separator: "\n")); return }
        DispatchQueue.global(qos: .userInitiated).async {
            let text = urls.map(\.libraryPath).joined(separator: "\n")
            DispatchQueue.main.async { finish(text) }
        }
    }

    /// 目标是当前目录里的子文件夹时，后台也要核对用户所见的目录版本。
    @discardableResult
    func transferFiles(_ urls: [URL], to destination: URL, move: Bool, originals: [MediaItem]? = nil,
                       target: MediaItem? = nil) -> Bool {
        guard !isSSHLocation, !urls.isEmpty, urls.allSatisfy(\.isFileURL), destination.isFileURL, canAcceptFileDrop else { return false }
        let folder = target ?? (destination == session.directory ? nil :
            session.items.prefix(while: \.isDirectory).first { $0.url == destination })
        runFileJob(.transfer(destination: destination, move: move), urls: urls,
                   expectedItems: originals ?? session.selectedItems,
                   expectedDestination: folder, verb: move ? L("移动") : L("拷贝"))
        return true
    }

    @objc func copySelection() {
        if isSSHLocation { sshCopySelection(cut: false); return }
        guard canUseFileMenu, !isReadOnlyLibrary else { return }
        let items = session.selectedItems
        guard !items.isEmpty else { return }
        guard fileClipboard.copy(items: items) else {
            setStatus(L("无法写入剪贴板"), .error)
            return
        }
        setStatus(L("已拷贝 %@ 项", String(items.count)))
    }

    @objc func toggleInspector() {
        transition?.finish()
        gridController.pauseBackgroundWorkForInteractiveResize()
        let opening = !inspectorVisible
        if opening {
            inspector.show(item: session.current)
        } else { inspector.cancelPendingReads() }
        inspectorVisible = opening
        configureInfoItem(toolbarItem(.photoInfo))
    }

    @objc func toggleSidebar() {
        transition?.finish()
        gridController.pauseBackgroundWorkForInteractiveResize()
        sidebarVisible.toggle()
    }

    @objc func toggleFilenames() {
        let next = !gridController.showsFilenames
        gridController.setShowsFilenames(next, persist: true)
    }

    @objc func zoomIn() { zoomWall(by: 1) }
    @objc func zoomOut() { zoomWall(by: -1) }
    @objc func fitToWindow() { zoomWall(by: 0) }

    @objc func showActualPixels() {
        guard viewMode == .single, let target = canvas.pixelZoom, (1...canvas.maximumZoom).contains(target) else { return }
        cancelDetailGesture()
        transition?.finish()
        canvas.setZoom(target)
    }

    private func zoomWall(by steps: Int) {
        cancelDetailGesture()
        transition?.finish()
        switch viewMode {
        case .grid:
            if steps == 0 { gridController.setZoom(.five) }
            else { gridController.stepZoom(steps) }
        default:
            switchMode(.single)
            switch steps {
            case 1: canvas.setZoom(canvas.zoom * 1.25)
            case -1: canvas.setZoom(canvas.zoom / 1.25)
            default: canvas.setZoom(1)
            }
        }
    }

    @objc func previousPhoto() { step(-1) }
    @objc func nextPhoto() { step(1) }

    private var metadataTarget: MediaItem? {
        guard session.selection.count == 1, let item = session.current, !item.isDirectory,
              item.url.isFileURL || item.isPhoto else { return nil }
        return item
    }

    @objc func copyExif() {
        copySelectedMetadata(to: AppPreferences.pasteboard)
    }

    /// 即使信息栏收起，菜单命令也只读取当前选中的文件。等待期间不覆盖新剪贴板。
    func copySelectedMetadata(to pasteboard: NSPasteboard) {
        guard let item = metadataTarget else { return }
        let originalChange = pasteboard.changeCount
        let asRaw = inspectorVisible && inspector.isShowingRaw
        readMetadata(item, raw: asRaw) { [weak self] text in
            guard pasteboard.changeCount == originalChange else {
                self?.setStatus(L("剪贴板已更改，未复制"))
                return
            }
            pasteboard.clearContents()
            let ok = pasteboard.setString(text, forType: .string)
            self?.setStatus(ok ? L("已复制 EXIF") : L("复制失败"), ok ? .notice : .error)
        }
    }

    @objc func reloadExif() {
        guard let item = metadataTarget else { return }
        MetadataStore.shared.invalidate(item.url)
        inspector.invalidateCachedContent()
        let asRaw = inspectorVisible && inspector.isShowingRaw
        readMetadata(item, raw: asRaw) { [weak self] _ in self?.setStatus(L("已更新元数据")) }
    }

    private func readMetadata(_ item: MediaItem, raw: Bool, completion: @escaping (String) -> Void) {
        metadataActionID &+= 1
        let token = metadataActionID
        let stamp = item.version
        setStatus(L("正在读取元数据…"), .metadata)
        let receive: (String?, String?) -> Void = { [weak self] text, error in
            guard let self, self.metadataActionID == token else { return }
            guard self.metadataTarget == item else {
                if self.statusKind == .metadata { self.setStatus("") }
                return
            }
            if self.inspectorVisible { self.inspector.show(item: item) }
            guard let text, !text.isEmpty else {
                self.setStatus(L("读取元数据失败：") + (error ?? L("没有可用数据")), .error)
                return
            }
            completion(text)
        }
        if raw {
            MetadataStore.shared.requestRawResult(for: item.url, stamp: stamp) { result in
                switch result {
                case .success(let text): receive(text, nil)
                case .failure(let error): receive(nil, ExifTool.describe(error))
                }
            }
        } else {
            MetadataStore.shared.request(for: item.url, stamp: stamp) { [weak self] result in
                guard let self else { return }
                switch result {
                case .success(let metadata):
                    if item.isPhoto { self.session.mergeMetadata(PhotoMetadata(exif: metadata), for: item) }
                    receive(MetadataPresenter.plainText(for: metadata), nil)
                case .failure(let error): receive(nil, ExifTool.describe(error))
                }
            }
        }
    }

    @objc func focusSearch() {
        if viewMode == .single { dismissDetail(animated: false) }
        if compactSearch.isShown { compactSearch.close() }
        if searchField.window != nil, !searchField.isHiddenOrHasHiddenAncestor,
           window?.toolbar?.visibleItems?.contains(where: { $0.itemIdentifier == .photoSearch }) == true {
            window?.makeFirstResponder(searchField)
            return
        }
        let popup = NSViewController()
        popup.view = NSView(frame: NSRect(x: 0, y: 0, width: 264, height: 48))
        let field = BrowserSearchField(frame: NSRect(x: 12, y: 11, width: 240, height: 26))
        configureSearchField(field)
        popup.view.addSubview(field)
        compactSearch.contentViewController = popup
        showPopover(compactSearch, for: .photoSearch)
        field.window?.makeFirstResponder(field)
    }

    @objc func selectAllItems() {
        if let editor = activeTextEditor { editor.selectAll(nil); return }
        if hasFileFocus, viewMode != .single { session.selectAll() }
    }

    @objc func sortByName() { applySort(.name) }
    @objc func sortByDate() { applySort(.dateModified) }
    @objc func sortByCreatedDate() { applySort(.dateCreated) }
    @objc func sortBySize() { applySort(.size) }
    @objc func sortByKind() { applySort(.kind) }

    private func applySort(_ key: SortKey) {
        session.toggleSort(key)
    }

    /// Preserve the caller's view and selection. Presenting a file never pushes
    /// a directory into the back / forward history or changes system full screen.
    func switchMode(_ mode: ViewMode) {
        guard mode != viewMode else { syncModeSelection(); return }
        if detailGesture != nil { cancelGestures() }
        if mode == .single {
            let index = session.selection.first(where: { session.item(at: $0).map(canPreview) == true })
                ?? session.items.firstIndex(where: canPreview)
            presentDetail(at: index)
            return
        }
        if viewMode == .single {
            dismissDetail(animated: mode == browseMode)
            if mode == browseMode { return }
        }
        transition?.finish()
        // Match the place the user is actually browsing. An offscreen selection
        // is still a selection, but must not pull the new viewport back to it.
        let anchor = browseMode == .grid ? gridController.browsingAnchor : listController.browsingAnchor
        viewMode = mode
        browseMode = mode
        refreshUI()
        revealBrowserItem(at: anchor)
        syncModeSelection()
    }

    private var browsingView: NSView {
        browseMode == .grid ? gridController.view : listController.view
    }

    private func browseSource(at index: Int, fallback: CGImage? = nil) -> BrowserTransitionSource? {
        if browseMode == .grid {
            return gridController.transitionSource(at: index, in: contentHost, fallback: fallback)
        }
        return listController.transitionSource(at: index, in: contentHost, fallback: fallback)
    }

    private func detailSource(_ item: MediaItem, fallback: CGImage? = nil) -> BrowserTransitionSource? {
        let current = singleController.transitionContent(for: item)
        guard let image = current?.image ?? fallback else { return nil }
        let imageRect = current?.frame ?? BrowserTransitionSource.imageRect(for: image, in: canvas.bounds, fill: false)
        let frame = canvas.convert(imageRect, to: contentHost)
        return BrowserTransitionSource(image: image, frame: frame, imageFrame: frame, cornerRadius: 0)
            .clipped(to: contentHost.bounds)
    }

    private func presentDetail(at index: Int?, restoring group: IndexSet? = nil) {
        guard viewMode != .single else { return }
        QuickLookPresenter.shared.closeIfVisible()
        let item = index.flatMap(session.item(at:))
        let reversal = transition?.item == item ? transition?.current : nil
        if transition?.isInteractive != true || transition?.item != item || transition?.opening != true {
            transition?.finish()
        }
        let borrowed = recentDetail.flatMap {
            $0.item == item && $0.revision == session.listingRevision ? $0.image : nil
        }
        recentDetail = nil
        let from = reversal?.source ?? index.flatMap { browseSource(at: $0, fallback: borrowed) }
        let original = group ?? session.selection
        if original.count > 1, let index, original.contains(index) {
            let snapshot: BrowserSession.SelectionSnapshot = original.count > 4096
                ? .init(items: session.items, rows: original, revision: session.listingRevision)
                : .init(original.compactMap(session.item(at:)))
            selectionBeforePreview = (session.directory, snapshot)
        } else {
            selectionBeforePreview = nil
        }
        transitioningMode = true
        defer {
            singleController.openingBackdrop = nil
            transitioningMode = false
        }
        // Opening again before the wall loaded its first thumbnail should
        // immediately accept zoom, using the matching transition's pixels.
        if let item, let pixels = reversal?.source.image ?? borrowed {
            singleController.openingBackdrop = (item, pixels)
        }
        setPresentation(.single)
        if let index, session.selection != IndexSet(integer: index) {
            session.select(index: index)
        } else {
            refreshUI()
        }
        syncModeSelection()
        window?.layoutIfNeeded()
        focusContent()
        let to = item.flatMap { detailSource($0, fallback: from?.image) }
        runTransition(for: item, from: from, to: to, opening: true, opacity: reversal?.opacity)
    }

    private func dismissDetail(animated: Bool = true) {
        guard viewMode == .single else { return }
        let item = session.current
        let index = session.selection.first
        let reversal = transition?.item == item ? transition?.current : nil
        let from = reversal?.source ?? item.flatMap { detailSource($0) }
        if let item, item.isPhoto, let image = from?.image, memoryPressureLevel == .normal {
            let id = UUID()
            recentDetail = (item, session.listingRevision, image, id)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                if self?.recentDetail?.id == id { self?.recentDetail = nil }
            }
        }
        if !animated || transition?.isInteractive != true || transition?.item != item || transition?.opening != false {
            transition?.finish()
        }
        transitioningMode = true
        defer { transitioningMode = false }
        var restored = session.selection
        if let saved = selectionBeforePreview, saved.directory == session.directory {
            restored = saved.selection.matches(in: session.items, revision: session.listingRevision)
        }
        selectionBeforePreview = nil
        setPresentation(browseMode)
        if restored != session.selection { session.setSelection(restored) }
        else { refreshUI() }
        syncModeSelection()
        revealBrowserItem(at: index)
        window?.layoutIfNeeded()
        focusContent()
        guard animated else { return }
        let to = index.flatMap { browseSource(at: $0, fallback: from?.image) }
        runTransition(for: item, from: from, to: to, opening: false, opacity: reversal?.opacity)
    }

    private func setPresentation(_ mode: ViewMode) {
        filterPopover.close()
        compactSearch.close()
        viewMode = mode
        if statusKind == .zoom { setStatus("") }
        let showing = mode == .single
        window?.titleVisibility = showing ? .hidden : .visible
        window?.toolbar = showing ? detailToolbar : browsingToolbar
        if !showing {
            window?.title = session.directory?.browserFolderName ?? "RawGlance"
        }
        updateStatusVisibility()
    }

    private func runTransition(for item: MediaItem?, from: BrowserTransitionSource?,
                               to: BrowserTransitionSource?, opening: Bool, opacity: Float?,
                               interactive: Bool = false) {
        let browser = browsingView
        if !interactive, let transition, transition.isInteractive {
            if let to { transition.continueTo(to) }
            else { transition.finish() }
            return
        }
        guard let item, let from, let to, window?.isVisible == true,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              !contentHost.bounds.isEmpty else {
            if interactive { return }
            browser.isHidden = opening
            if opening { gridController.fileTransition.finish() }
            return
        }
        browser.isHidden = false
        let grid = browseMode == .grid
        if grid { gridController.setDetailTransitionURL(item.url) }
        else { listController.setDetailTransitionURL(item.url) }
        if opening || interactive { singleController.view.alphaValue = 0 }
        let effect = DetailTransition(host: contentHost, item: item, from: from, to: to,
                                      opening: opening, opacity: opacity) { [weak self] in
            guard let self else { return }
            self.singleController.view.alphaValue = 1
            self.browsingView.isHidden = self.viewMode == .single
            if grid {
                self.gridController.setDetailTransitionURL(nil)
                if opening { self.gridController.fileTransition.finish() }
            } else {
                self.listController.setDetailTransitionURL(nil)
            }
            self.transition = nil
        }
        transition = effect
        if interactive { effect.scrub(to: 0) } else { effect.start() }
    }

    private func updateDetailTitle() {
        guard viewMode == .single else { return }
        let item = session.current
        let name = item?.name ?? session.directory?.browserFolderName ?? "RawGlance"
        let stamp = item.flatMap { session.metadata(for: $0)?.captureTimestamp }
        let position = session.selection.first.map { "\($0 + 1) / \(session.items.count)" } ?? ""
        detailTitle.update(name: name, timestamp: stamp, position: position)
        if window?.title != name { window?.title = name }
        if let title = toolbarItem(.detailTitle), title.label != name { title.label = name }
    }

    private func revealBrowserItem(at index: Int?) {
        guard viewMode != .single, let index else { return }
        // A key can immediately follow a view switch, before AppKit has sized
        // the new clip view. Resolve the viewport before testing visibility.
        window?.layoutIfNeeded()
        if browseMode == .grid { gridController.revealItem(at: index) }
        else { listController.revealItem(at: index) }
    }

    func step(_ delta: Int) {
        transition?.finish()
        session.step(delta)
        revealBrowserItem(at: session.selection.first)
    }

    static func isTrashShortcut(_ event: NSEvent) -> Bool {
        event.type == .keyDown && event.keyCode == 51 && !event.isARepeat &&
            event.modifierFlags.intersection([.command, .control, .option, .shift, .function]) == [.command]
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        switch event.keyCode {
        case 53 where viewMode == .single: switchMode(browseMode); focusContent(); return true
        case 123 where viewMode == .single: step(-1); return true
        case 124 where viewMode == .single: step(1); return true
        case 115, 119:
            transition?.finish()
            if event.keyCode == 115 { session.selectFirst() } else { session.selectLast() }
            revealBrowserItem(at: session.selection.first)
            return true
        case 36, 76: openSelection(); return true
        case 49:
            if viewMode == .single { singleController.handleSpace(); return true }
            return previewFromKeyboard()
        default: return false
        }
    }

    /// Quick Look remains available from the menu and for unsupported files.
    private func previewFromKeyboard() -> Bool {
        if QuickLookPresenter.shared.isVisible {
            QuickLookPresenter.shared.closeIfVisible()
            return true
        }
        guard !session.selection.isEmpty else { return false }
        if let index = session.selection.first(where: { session.item(at: $0).map(canPreview) == true }) {
            presentDetail(at: index)
        } else {
            showQuickLook()
        }
        return true
    }

    /// 系统 Quick Look 浮窗处于激活态时，把方向键转发回当前照片墙/列表，实现边按方向键边同步切换预览。
    func forwardNavigationKeyFromQuickLook(_ event: NSEvent) -> Bool {
        switch viewMode {
        case .grid:
            gridController.collection.keyDown(with: event)
            return true
        case .list:
            listController.table.keyDown(with: event)
            return true
        case .single:
            if event.keyCode == 123 { step(-1); return true }
            if event.keyCode == 124 { step(1); return true }
            return false
        }
    }

    // MARK: - UI refresh

    func refreshUI(force: Bool = false) {
        guard !session.browsingSuspended else { return }
        refreshSSHCommands()
        if gestureListing != session.listingRevision || lastDisplayedDirectory != session.directory {
            gestureListing = session.listingRevision
            cancelGestures()
        }
        if let active = detailGesture ?? returningDetail,
           active.selection != session.selection || session.item(at: active.index) != active.item {
            cancelDetailGesture()
        }
        if !transitioningMode, let effect = transition, !effect.isInteractive, effect.item != session.current {
            effect.finish()
        }
        if viewMode == .single, !transitioningMode, !session.isLoading, session.directory != nil,
           session.current?.isDirectory != false {
            dismissDetail(animated: false)
            return
        }
        if lastDisplayedDirectory != session.directory {
            lastDisplayedDirectory = session.directory
            pathControl.showDirectory(session.directory)
            // 只设置标题文字。绑定 representedURL 会让 AppKit 在悬停前就同步读取目录图标。
            window?.title = session.directory?.browserFolderName ?? "RawGlance"
        }
        // Navigation enablement is AppKit's: `validateToolbarItem` answers for these items.
        window?.toolbar?.validateVisibleItems()
        let searchMenu = toolbarItem(.photoSearch)?.menuFormRepresentation
        searchMenu?.title = session.searchText.isEmpty ? L("筛选文件名…") : L("文件名含「%@」…", session.searchText)
        toolbarItem(.navigationBack)?.toolTip = viewMode == .single ? L("返回%@", browseMode.title) : L("返回")
        updateFilterButton()
        if filterPopover.isShown { filterChoices.update(from: session) }
        (toolbarItem(.sortOrder) as? SortToolbarItem)?.apply(sortKey: session.sortKey, ascending: session.ascending)
        configureInfoItem(toolbarItem(.photoInfo))
        activate(viewMode)
        switch viewMode {
        case .list:
            listController.reload()
            if force { revealBrowserItem(at: session.selection.first) }
        case .grid:
            gridController.reload()
            if force { revealBrowserItem(at: session.selection.first) }
        case .single:
            // A pull-down gesture reveals the mounted browser *before* dismissal.
            // Keep AppKit’s counts and item identities current without resuming I/O.
            if browseMode == .grid { gridController.synchronizeBackgroundListing() }
            else { listController.synchronizeBackgroundListing() }
            if transitioningMode { window?.layoutIfNeeded() }
            singleController.showSelection()
            updateDetailTitle()
        }
        updateSelectionLabel()
        updateEmptyState()
        if inspectorVisible { inspector.show(item: session.current) }
        QuickLookPresenter.shared.syncIfVisible(browser: self)
        if emptyState.superview !== contentHost {
            contentHost.addSubview(emptyState)
            NSLayoutConstraint.activate([
                emptyState.centerXAnchor.constraint(equalTo: contentHost.centerXAnchor),
                emptyState.centerYAnchor.constraint(equalTo: contentHost.centerYAnchor),
                emptyState.widthAnchor.constraint(lessThanOrEqualTo: contentHost.widthAnchor, constant: -32)
            ])
        }
        contentHost.addSubview(emptyState, positioned: .above, relativeTo: nil)
        updateStats()
    }

    private func updateStats() {
        let pipeline = browseMode == .grid ? gridController.thumbnails : listController.thumbnails
        let read = byteFormatter.string(fromByteCount: Int64(pipeline.bytesTransferred))
        let tip = L("缩略图 %@ 张 · 读取 %@", String(pipeline.decodedCount), read)
        statsLabel.toolTip = tip

        let count = session.items.count
        let total = session.totalUnfilteredCount
        let selected = session.selection.count
        let summary: String
        if session.directory == nil || selected == 1 {
            summary = ""
        } else if selected > 1 {
            summary = L("已选 %@ / %@ 项", String(selected), String(count))
        } else if total > count {
            summary = L("%@ / %@ 项", String(count), String(total))
        } else {
            summary = L("%@ 项", String(count))
        }
        if statsLabel.stringValue != summary { statsLabel.stringValue = summary }
        let shouldHide = summary.isEmpty
        if statsLabel.isHidden != shouldHide { statsLabel.isHidden = shouldHide }
    }

    /// The selected file's name, whatever mode is showing it.
    private func updateSelectionLabel() {
        guard session.selection.count == 1,
              let index = session.selection.first,
              let item = session.item(at: index) else {
            selectionLabel.stringValue = ""
            selectionLabel.toolTip = nil
            if !selectionLabel.isHidden { selectionLabel.isHidden = true }
            return
        }
        selectionLabel.stringValue = "\(item.name) · \(index + 1) / \(session.items.count)"
        selectionLabel.toolTip = item.url.libraryPath
        selectionLabel.isHidden = viewMode == .single
    }

    /// Test hook: what the status bar is showing for the current selection.
    var selectionLabelText: String { selectionLabel.stringValue }

    private func updateStatusVisibility() {
        let detail = viewMode == .single
        statusBar.overlaysMedia = detail
        detailStatusBackground.isHidden = !detail || statusLabel.isHidden
        statusLabel.textColor = statusKind.isError ? .systemRed : (detail ? .labelColor : .secondaryLabelColor)
        pathControl.isHidden = detail
        statusSeparator.isHidden = detail
        statusBar.isHidden = detail && statusLabel.isHidden
    }

    private var statusKind: BrowserSession.StatusKind = .notice

    func setStatus(_ text: String, _ kind: BrowserSession.StatusKind = .notice) {
        // A folder refresh must not erase the result of a user-initiated file operation.
        let wasDirectory = statusKind == .opening || statusKind == .directory
        if kind == .directoryDone {
            // Leave the warning in place while retrying. Only an accepted
            // listing can dismiss it, and only if it is still the active message.
            if wasDirectory || statusKind == .directoryError { setStatus("") }
            return
        }
        if kind == .directory && !wasDirectory && !statusLabel.isHidden { return }
        statusKind = kind
        statusClearToken &+= 1
        let token = statusClearToken
        let isBusy = kind == .opening || kind == .directory || kind == .busy || kind == .cancelling || kind == .metadata
        let isError = kind.isError
        statusLabel.stringValue = text
        statusLabel.toolTip = text.isEmpty ? nil : text
        statusLabel.isHidden = text.isEmpty
        updateStatusVisibility()
        if isBusy {
            spinner.isHidden = false
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
            spinner.isHidden = true
            if !text.isEmpty && !isError && !(kind == .zoom && canvas.isMagnifying) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                    guard let self, self.statusClearToken == token else { return }
                    self.statusLabel.stringValue = ""
                    self.statusLabel.isHidden = true
                    self.updateStatusVisibility()
                }
            }
        }
    }

    // MARK: - Toolbar actions

    private func updateFilterButton() {
        (toolbarItem(.contentFilter) as? FilterToolbarItem)?.apply(session.filters, progress: session.photoCatalog.progress)
    }

    @objc func showFilters() {
        if filterPopover.isShown { filterPopover.close(); return }
        filterChoices.update(from: session)
        let host = NSHostingController(rootView: PhotoFilterView(choices: filterChoices))
        host.view.setFrameSize(host.view.fittingSize)
        filterPopover.contentViewController = host
        showPopover(filterPopover, for: .contentFilter)
    }

    /// 由系统处理工具栏溢出位置。用户自定义移除项目时，菜单仍能从内容区打开。
    private func showPopover(_ popover: NSPopover, for id: NSToolbarItem.Identifier) {
        popover.behavior = .transient
        if let item = toolbarItem(id), window?.toolbar?.isVisible == true {
            popover.show(relativeTo: item)
        } else {
            let area = contentHost.safeAreaRect
            let point = NSRect(x: area.maxX - 28, y: area.maxY - 4, width: 1, height: 1)
            popover.show(relativeTo: point, of: contentHost, preferredEdge: .minY)
        }
    }

    @objc func setAppearanceMode(_ sender: Any?) {
        guard let raw = (sender as? NSMenuItem)?.representedObject as? String,
              let mode = AppAppearanceMode(rawValue: raw) else { return }
        AppPreferences.appearanceMode = mode
        Task { @MainActor in
            SettingsWindowController.shared.model.refreshPreferences()
        }
    }

    @objc private func searchChanged(_ sender: NSSearchField) {
        if sender !== searchField { searchField.stringValue = sender.stringValue }
        session.searchText = sender.stringValue
        if let event = NSApp.currentEvent, event.type == .keyDown,
           event.keyCode == 36 || event.keyCode == 76,
           (sender.currentEditor() as? NSTextView)?.hasMarkedText() != true {
            compactSearch.close()
            focusContent()
        }
    }

    // MARK: - Menu validation

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(exportSSHOriginals) { return canUseFileMenu && canExportSSH }
        if menuItem.action == #selector(showSSHTrash) { return canUseFileMenu && canOrganizeSSH }
        if isSSHLocation {
            switch menuItem.action {
            case #selector(showQuickLook), #selector(showFileInfo), #selector(showCurrentFolderInfo),
                 #selector(openWithApplication(_:)), #selector(openWithOtherApplication), #selector(revealInFinder),
                 #selector(deletePermanently): return false
            case #selector(copySelection), #selector(cutSelection):
                return canUseFileMenu && canOrganizeSSH && !session.selection.isEmpty
            case #selector(copyFocusedSelection), #selector(cutFocusedSelection):
                if activeTextEditor == nil { return hasFileFocus && canOrganizeSSH && !session.selection.isEmpty }
            case #selector(pasteSelection), #selector(moveFocusedPastedItems):
                if activeTextEditor == nil { return hasFileFocus && canOrganizeSSH && sshClipboard != nil }
            case #selector(renameSelection):
                return canUseFileMenu && canOrganizeSSH && session.selection.count == 1
            case #selector(newFolder): return canUseFileMenu && canOrganizeSSH
            case #selector(moveFocusedSelectionToTrash), #selector(moveToTrash):
                menuItem.title = L("移到图库废纸篓")
                let focus = menuItem.action == #selector(moveFocusedSelectionToTrash) ? hasFileFocus : canUseFileMenu
                return focus && canOrganizeSSH && !session.selection.isEmpty
            case #selector(putBackLastTrash):
                return canUseFileMenu && activeTextEditor == nil && canOrganizeSSH && sshHistory(false)?.isTrash == true
            case #selector(undoFileOperation), #selector(redoFileOperation):
                if activeTextEditor == nil {
                    let redo = menuItem.action == #selector(redoFileOperation)
                    menuItem.title = redo ? L("重做") : L("撤销")
                    guard hasFileFocus, canOrganizeSSH, let batch = sshHistory(redo) else { return false }
                    menuItem.title = redo ? L("重做%@", batch.verb) : L("撤销%@", batch.verb)
                    return true
                }
            case #selector(openItem):
                return viewMode != .single && (session.current?.isDirectory == true || session.selectedItems.contains(where: canPreview))
            default: break
            }
        }
        switch menuItem.action {
        case #selector(undoFileOperation), #selector(redoFileOperation):
            let redo = menuItem.action == #selector(redoFileOperation)
            menuItem.title = redo ? L("重做") : L("撤销")
            if let editor = activeTextEditor {
                guard editor.isEditable, let manager = editor.undoManager else { return false }
                return redo ? manager.canRedo : manager.canUndo
            }
            guard hasFileFocus, canStartFileWrite,
                  let batch = redo ? redoBatches.last : undoBatches.last else { return false }
            menuItem.title = redo ? L("重做%@", batch.verb) : L("撤销%@", batch.verb)
            return true
        case #selector(putBackLastTrash):
            return canUseFileMenu && activeTextEditor == nil && canStartFileWrite && undoBatches.last?.kind == .trash
        case #selector(toggleInspector):
            menuItem.title = inspectorVisible ? L("隐藏信息栏") : L("显示信息栏")
            menuItem.state = inspectorVisible ? .on : .off
            return true
        case #selector(toggleSidebar):
            menuItem.title = sidebarVisible ? L("隐藏侧边栏") : L("显示侧边栏")
            menuItem.state = sidebarVisible ? .on : .off
            return true
        case #selector(toggleFilenames):
            guard viewMode != .single else { return false }
            menuItem.title = gridController.showsFilenames ? L("隐藏文件名") : L("显示文件名")
            menuItem.state = gridController.showsFilenames ? .on : .off
            return true
        case #selector(copyExif), #selector(reloadExif):
            return metadataTarget != nil
        case #selector(cutFocusedSelection), #selector(copyFocusedSelection):
            if let editor = activeTextEditor {
                let allowed = menuItem.action == #selector(cutFocusedSelection) ? editor.isEditable : editor.isSelectable
                return allowed && editor.selectedRange().length > 0
            }
            return hasFileFocus && !session.selection.isEmpty
        case #selector(cutSelection), #selector(copySelection):
            return canUseFileMenu && !session.selection.isEmpty
        case #selector(selectAllItems):
            if let editor = activeTextEditor { return editor.isSelectable }
            return hasFileFocus && viewMode != .single
        case #selector(hardRefreshFolder):
            return !isRefreshingCache && session.directory != nil && !session.isLoading
        case #selector(moveFocusedSelectionToTrash), #selector(moveToTrash), #selector(deletePermanently):
            let count = viewMode == .single ? deletionTargets.count : session.selection.count
            if menuItem.action != #selector(deletePermanently) {
                menuItem.title = count > 1 ? L("将 %@ 项移到废纸篓", String(count)) : L("移到废纸篓")
            }
            let allowed = menuItem.action == #selector(moveFocusedSelectionToTrash) ? hasFileFocus : canUseFileMenu
            return allowed && count > 0 && canStartFileWrite
        case #selector(openItem): return viewMode != .single && !session.selection.isEmpty
        case #selector(showQuickLook), #selector(copyFilePaths), #selector(revealInFinder):
            return !session.selection.isEmpty
        case #selector(showFileInfo):
            return !session.selection.isEmpty || session.directory != nil
        case #selector(showCurrentFolderInfo):
            return session.directory != nil
        case #selector(renameSelection):
            return canUseFileMenu && canStartFileWrite && session.selection.count == 1
        case #selector(newFolder):
            return canUseFileMenu && canStartFileWrite && session.directory != nil
        case #selector(pasteItems(_:)), #selector(movePastedItems(_:)):
            return validPasteContext(menuItem) != nil
        case #selector(pasteSelection), #selector(moveFocusedPastedItems):
            if menuItem.action == #selector(pasteSelection), let editor = activeTextEditor { return editor.isEditable }
            return hasFileFocus && canStartFileWrite && session.directory != nil && !fileClipboard.isEmpty
        case #selector(goBack):
            menuItem.title = viewMode == .single ? L("返回%@", browseMode.title) : L("返回")
            return canGoBack
        case #selector(goForward): return canGoForward
        case #selector(goUp):
            guard let directory = session.directory else { return false }
            return directory.path != "/"
        case #selector(openFolder), #selector(focusSearch), #selector(reloadFolder),
             #selector(showMainWindowAction):
            return true
        case #selector(setViewMode):
            guard viewMode != .single else { menuItem.state = .off; return false }
            if let raw = menuItem.representedObject as? Int {
                menuItem.state = raw == viewMode.rawValue ? .on : .off
            }
            return true
        case #selector(setAppearanceMode):
            if let raw = menuItem.representedObject as? String {
                menuItem.state = raw == AppPreferences.appearanceMode.rawValue ? .on : .off
            }
            return true
        case #selector(sortByName):
            menuItem.state = session.sortKey == .name ? .on : .off
            return true
        case #selector(sortByDate):
            menuItem.state = session.sortKey == .dateModified ? .on : .off
            return true
        case #selector(sortByCreatedDate):
            menuItem.state = session.sortKey == .dateCreated ? .on : .off
            return true
        case #selector(sortBySize):
            menuItem.state = session.sortKey == .size ? .on : .off
            return true
        case #selector(sortByKind):
            menuItem.state = session.sortKey == .kind ? .on : .off
            return true
        case #selector(showActualPixels):
            guard viewMode == .single, let target = canvas.pixelZoom else { return false }
            return (1...canvas.maximumZoom).contains(target)
        case #selector(zoomIn), #selector(zoomOut), #selector(fitToWindow):
            if menuItem.action == #selector(fitToWindow) {
                menuItem.title = viewMode == .single ? L("适应窗口") : L("复位缩略图大小")
            } else {
                menuItem.title = zoomLabels[menuItem.action == #selector(zoomIn) ? 1 : 0]
            }
            return viewMode != .list
        case #selector(previousPhoto): return session.canStep(-1)
        case #selector(nextPhoto): return session.canStep(1)
        default:
            return true
        }
    }

    // MARK: - Compatibility surface used by the standalone test program

    var files: [URL] { session.items.map(\.url) }
    var viewModeForTesting: String { "\(viewMode)" }
    /// Test hook: the same route the toolbar's −/+ control takes.
    func stepZoomForTesting(_ delta: Int) { zoomWall(by: delta) }
    var toolbarForTesting: NSToolbar? { window?.toolbar }
    var detailTransitionForTesting: DetailTransition? { transition }
    var detailTitleForTesting: DetailTitleView { detailTitle }
    var addressBarForTesting: FolderAddressBar { pathControl }
    /// Test hook: 侧栏重建过几次（挂载/卸载通知必须让它动起来）。
    var sidebarReloadCountForTesting: Int { sidebar.reloadCountForTesting }
    /// Test hook: 侧栏表格宽度 / 可视宽度（表格更宽时行右端的圆角会被裁掉）。
    var sidebarWidthsForTesting: (table: CGFloat, visible: CGFloat) { sidebar.widthsForTesting }
    /// Test hook: 侧栏某一行的图标颜色（挂载磁盘灰、位置与文件夹用强调色）。
    func sidebarIconTintForTesting(row: Int) -> NSColor? { sidebar.iconTintForTesting(row: row) }
    /// Test hook: 侧栏每一行的标题 / 是否分区 / 是否挂载磁盘。
    var sidebarRowSummariesForTesting: [(title: String, isSection: Bool, isVolume: Bool)] {
        sidebar.rowSummariesForTesting
    }
    /// Test hook: 侧栏某一行是否处于"强调"外观。
    func sidebarRowEmphasisForTesting(row: Int) -> Bool? { sidebar.rowEmphasisForTesting(row: row) }
    /// Test hook: 侧栏当前选中的行号。
    var sidebarSelectedRowForTesting: Int { sidebar.selectedRowForTesting }
    /// Test hook: 侧栏选中行（整行）在侧栏坐标里的位置。
    var sidebarSelectedRowFrameForTesting: NSRect? { sidebar.selectedRowFrameForTesting }
    /// Test hook: 正在盯的目录（只可能是当前浏览的这一层）。
    var watchedDirectoryForTesting: URL? { directoryWatcher.watched }
    /// Test hook: 当前目录的 −/+ 两个分段控件的提示文字（方向和实际效果必须一致）。
    var zoomSegmentToolTipsForTesting: [String] {
        guard let control = segmentedControl(.zoomLevel) else { return [] }
        return (0..<control.segmentCount).map { control.toolTip(forSegment: $0) ?? "" }
    }
    /// Test hook: whether the "nothing to show here" placeholder is on screen.
    var emptyTitleForTesting: String { emptyTitle.stringValue }
    var emptyStateHiddenForTesting: Bool { emptyState.isHidden }
    /// Collapse state lives in the split items, so these report what is actually on screen
    /// rather than the `isHidden` flag the old hand-positioned panes used.
    var inspectorCollapsed: Bool { splitController.isInspectorCollapsed }
    var sidebarCollapsed: Bool { splitController.isSidebarCollapsed }
    var singleViewSubviewsForTesting: [NSView] { singleController.view.subviews }
    var singlePipelineStatsForTesting: String { singleController.pipelineStatsForTesting }
    var contentHostForTesting: NSView { contentHost }
    var statusBarForTesting: NSView { statusBar }
    var detailStatusBackgroundForTesting: NSView { detailStatusBackground }
    /// Test hook: 状态栏左边那行字（目录不可用之类的如实汇报都在这里）。
    var statusTextForTesting: String { statusLabel.stringValue }
    var gridControllerIsVisible: Bool { installed === gridController && gridController.view.superview != nil }
    var listControllerIsVisible: Bool { installed === listController && listController.view.superview != nil }
    var singleControllerIsVisible: Bool { installed === singleController && singleController.view.superview != nil }
    var singleControllerForTesting: SinglePhotoViewController { singleController }
    var index: Int { session.selection.first ?? 0 }
    var displayedIndex: Int? { singleController.displayedIndexForTesting }
    var scanning: Bool { session.isLoading }

    func select(_ requestedIndex: Int) {
        session.select(index: requestedIndex)
    }
}

// MARK: - Toolbar items

extension NSToolbarItem.Identifier {
    static let detailTitle = NSToolbarItem.Identifier("RawGlance.detailTitle")
    static let navigationBack = NSToolbarItem.Identifier("PhotoBrowser.navigation.back")
    static let navigationForward = NSToolbarItem.Identifier("PhotoBrowser.navigation.forward")
    static let navigationUp = NSToolbarItem.Identifier("PhotoBrowser.navigation.up")
    static let folderPath = NSToolbarItem.Identifier("PhotoBrowser.folderPath")
    static let viewMode = NSToolbarItem.Identifier("PhotoBrowser.viewMode")
    static let zoomLevel = NSToolbarItem.Identifier("PhotoBrowser.zoomLevel")
    static let zoomLabel = NSToolbarItem.Identifier("PhotoBrowser.zoomLabel")
    static let gridStyle = NSToolbarItem.Identifier("PhotoBrowser.gridStyle")
    static let contentFilter = NSToolbarItem.Identifier("PhotoBrowser.contentFilter")
    static let sortOrder = NSToolbarItem.Identifier("PhotoBrowser.sortOrder")
    static let photoSearch = NSToolbarItem.Identifier("PhotoBrowser.search")
    static let photoInfo = NSToolbarItem.Identifier("PhotoBrowser.inspector")
}

/// The toolbar is built entirely from system items and system controls, so macOS 27 supplies the
/// glass grouping, the overflow menu and the light/dark rendering. `.sidebarTrackingSeparator`
/// makes the leading section track the real sidebar, which only works because the content view
/// controller is now an `NSSplitViewController`.
extension BrowserController: NSToolbarDelegate {
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        if toolbar.identifier == NSToolbar.Identifier("RawGlance.DetailToolbar") {
            return [.toggleSidebar, .sidebarTrackingSeparator, .navigationBack, .zoomLevel,
                    .flexibleSpace, .detailTitle, .flexibleSpace, .photoInfo]
        }
        return [
            .toggleSidebar,
            .sidebarTrackingSeparator,
            .navigationBack, .navigationForward,
            .flexibleSpace,
            .viewMode,
            .zoomLevel,
            .gridStyle,
            .sortOrder,
            .contentFilter,
            .photoSearch,
            .photoInfo
        ]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [.space, .flexibleSpace]
    }

    func toolbar(_ toolbar: NSToolbar,
                 itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch identifier {
        case .toggleSidebar:
            return NSToolbarItem(itemIdentifier: .toggleSidebar)
        case .detailTitle:
            let item = NSToolbarItem(itemIdentifier: .detailTitle)
            item.label = L("信息")
            item.view = detailTitle
            item.isBordered = false
            item.visibilityPriority = .high
            return item
        case .navigationBack:
            return navigationButton(identifier, symbol: "chevron.left", title: L("返回"), action: #selector(goBack))
        case .navigationForward:
            return navigationButton(identifier, symbol: "chevron.right", title: L("前进"), action: #selector(goForward))
        case .viewMode:
            let actions = ViewMode.browsingModes.map { mode in
                let item = NSMenuItem(title: mode.title, action: #selector(setViewMode(_:)), keyEquivalent: "")
                item.representedObject = mode.rawValue
                return item
            }
            return glassItem(.viewMode, label: L("视图"), control: makeModeControl(), actions: actions)
        case .zoomLevel:
            let control = NSSegmentedControl()
            control.segmentCount = 2
            control.segmentStyle = .automatic
            control.trackingMode = .momentary
            let labels = zoomLabels
            for (index, prefix) in ["minus", "plus"].enumerated() {
                let label = labels[index]
                control.setImage(toolbarSymbol(prefix + ".magnifyingglass", label: label), forSegment: index)
                control.setToolTip(label, forSegment: index)
            }
            control.target = self
            control.action = #selector(zoomSegmentPressed(_:))
            let item = glassItem(.zoomLevel, label: L("缩放"), control: control,
                                 actions: [
                NSMenuItem(title: L("缩小缩略图"), action: #selector(zoomOut), keyEquivalent: ""),
                NSMenuItem(title: L("放大缩略图"), action: #selector(zoomIn), keyEquivalent: "")
            ])
            syncZoomSelection()
            return item
        case .gridStyle:
            let actions = GridStyle.allCases.map { style in
                let item = NSMenuItem(title: style.title, action: #selector(styleSegmentPressed(_:)), keyEquivalent: "")
                item.tag = style.rawValue
                return item
            }
            let item = glassItem(.gridStyle, label: L("排列"), control: makeStyleControl(), actions: actions)
            item.toolTip = L("适应 / 正方形")
            syncGridStyleSelection()
            return item
        case .contentFilter:
            return makeFilterItem()
        case .sortOrder:
            return makeSortItem()
        case .photoSearch:
            return makeSearchItem(inserting: flag)
        case .photoInfo:
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.label = L("信息")
            item.paletteLabel = item.label
            item.target = self
            item.action = #selector(toggleInspector)
            configureInfoItem(item)
            return item
        default:
            return nil
        }
    }

    // 返回和前进均为原生导航项，由 AppKit 将相邻的按钮组合到同一块背景中。
    private func navigationButton(_ id: NSToolbarItem.Identifier, symbol: String, title: String,
                                  action: Selector) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = title
        item.paletteLabel = title
        item.toolTip = title
        item.isNavigational = true
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        item.target = self
        item.action = action
        return item
    }

    private func configureInfoItem(_ item: NSToolbarItem?) {
        let title = inspectorVisible ? L("隐藏信息栏") : L("显示信息栏")
        guard let item, item.toolTip != title else { return }
        item.toolTip = title
        let symbol = NSImage(systemSymbolName: "sidebar.right", accessibilityDescription: title)
        item.image = inspectorVisible
            ? symbol?.withSymbolConfiguration(.init(paletteColors: [.controlAccentColor])) ?? symbol
            : symbol
    }

    private func toolbarSymbol(_ symbol: String, label: String) -> NSImage? {
        NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .regular))
    }

    private func glassItem(_ identifier: NSToolbarItem.Identifier, label: String,
                           control: NSSegmentedControl,
                           actions: [NSMenuItem]) -> NSToolbarItem {
        let item = GlassToolbarItem(identifier, control: control)
        item.label = label
        item.paletteLabel = label

        let overflow = NSMenuItem(title: label, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: label)
        for action in actions {
            action.target = self
            menu.addItem(action)
        }
        overflow.submenu = menu
        item.menuFormRepresentation = overflow
        return item
    }

    private func makeFilterItem() -> FilterToolbarItem {
        let item = FilterToolbarItem(itemIdentifier: .contentFilter)
        item.installMenu(title: L("筛选"), width: 84)
        item.button.target = self
        item.button.action = #selector(showFilters)
        item.menuFormRepresentation = NSMenuItem(title: L("筛选…"), action: #selector(showFilters), keyEquivalent: "")
        item.menuFormRepresentation?.target = self
        item.apply(session.filters, progress: session.photoCatalog.progress)
        return item
    }

    /// 由 AppKit 同时布局放大镜、字段编辑器、清除按钮和焦点环。
    /// 自定义面板的示例项不能复用窗口中正在编辑的搜索框。
    private func makeSearchItem(inserting: Bool) -> NSToolbarItem {
        let field = inserting ? searchField : BrowserSearchField()
        configureSearchField(field)
        let item = GlassSearchToolbarItem(.photoSearch, searchField: field)
        item.visibilityPriority = .low
        item.menuFormRepresentation = NSMenuItem(title: L("筛选文件名…"), action: #selector(focusSearch), keyEquivalent: "")
        item.menuFormRepresentation?.target = self
        return item
    }

    /// 固定宽度的全局「排序」下拉胶囊：与列表表头排序及「显示 → 排序」菜单双向同步，照片墙与列表均可直接一键排序且绝不跳位。
    private func makeSortItem() -> SortToolbarItem {
        let item = SortToolbarItem(.sortOrder, onSelectKey: { [weak self] key in
            guard let self else { return }
            self.session.toggleSort(key)
        }, onSelectDirection: { [weak self] ascending in
            guard let self else { return }
            self.session.setSort(key: self.session.sortKey, ascending: ascending)
        })
        item.apply(sortKey: session.sortKey, ascending: session.ascending)
        return item
    }

    /// One step smaller or larger, from either half of the control.
    @objc private func zoomSegmentPressed(_ sender: NSSegmentedControl) {
        zoomWall(by: sender.selectedSegment == 0 ? -1 : 1)
        syncZoomSelection()
    }

    private func makeModeControl() -> NSSegmentedControl {
        let modeControl = NSSegmentedControl()
        modeControl.segmentCount = ViewMode.browsingModes.count
        for (index, mode) in ViewMode.browsingModes.enumerated() {
            modeControl.setImage(toolbarSymbol(mode.symbol, label: mode.title), forSegment: index)
            modeControl.setToolTip(mode.title, forSegment: index)
        }
        modeControl.trackingMode = .selectOne
        modeControl.segmentStyle = .automatic
        if #available(macOS 27.0, *) { modeControl.role = .tabs }
        modeControl.selectedSegment = browseMode.rawValue
        modeControl.target = self
        modeControl.action = #selector(setViewMode(_:))
        return modeControl
    }
}

/// 工具栏中的自定义内容共用单层系统材质。宽度只取决于控件类型，不随文字和选中状态变化。
class GlassItem: NSToolbarItem {
    let glass = controlMaterial()

    func install(_ control: NSView, width: CGFloat? = nil, inset: CGFloat = 4) {
        let content = NSView()
        control.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(control)
        NSLayoutConstraint.activate([
            content.heightAnchor.constraint(equalToConstant: 36),
            control.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: inset),
            control.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -inset),
            control.centerYAnchor.constraint(equalTo: content.centerYAnchor)
        ])
        if let width { content.widthAnchor.constraint(equalToConstant: width).isActive = true }
        glass.cornerRadius = 18
        glass.enableInteractionFeedback()
        glass.contentView = content
        let holder = NSStackView(views: [glass])
        holder.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 4)
        view = holder
        isBordered = false
    }
}

final class GlassSearchToolbarItem: GlassItem {
    init(_ identifier: NSToolbarItem.Identifier, searchField: NSSearchField) {
        super.init(itemIdentifier: identifier)
        label = L("筛选文件名")
        paletteLabel = label
        // 保留系统的边框和内边距，焦点环覆盖玻璃轮廓，编辑时为两侧图标留出空间。
        searchField.controlSize = .large
        install(searchField, width: 184, inset: 3)
    }
}

final class GlassToolbarItem: GlassItem {
    let control: NSSegmentedControl

    init(_ identifier: NSToolbarItem.Identifier, control: NSSegmentedControl) {
        self.control = control
        super.init(itemIdentifier: identifier)
        control.controlSize = .large
        for index in 0..<control.segmentCount { control.setWidth(33, forSegment: index) }
        install(control)
    }
}

/// 菜单使用同一个数据源支持工具栏与窄窗口的溢出菜单。
class ToolbarMenuItem: GlassItem {
    let button = NSButton()

    var widthSamples: [String] { [] }

    func installMenu(title: String, width: CGFloat) {
        label = title
        paletteLabel = title
        button.isBordered = false
        button.font = .systemFont(ofSize: 13)
        button.imagePosition = .imageLeading
        button.imageHugsTitle = true
        button.alignment = .center
        button.contentTintColor = .labelColor
        button.target = self
        button.action = #selector(openMenu)
        button.toolTip = title
        button.heightAnchor.constraint(equalToConstant: 36).isActive = true
        let sample = widthSamples.map { ($0 as NSString).size(withAttributes: [.font: button.font ?? NSFont.systemFont(ofSize: 13)]).width }.max() ?? 0
        install(button, width: max(width, ceil(sample) + 36), inset: 0)
    }

    func updateMenu(_ menu: NSMenu) {
        let overflow = NSMenuItem(title: label, action: nil, keyEquivalent: "")
        overflow.submenu = menu
        menuFormRepresentation = overflow
        button.setAccessibilityLabel(label + L("、") + button.title)
    }

    @objc private func openMenu() {
        menuFormRepresentation?.submenu?.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: glass)
    }
}

final class FilterToolbarItem: ToolbarMenuItem {
    override var widthSamples: [String] { [L("补读中"), L("筛选 %@", "99")] }
    private var selected: PhotoFilters?
    private var loading = false

    func apply(_ selection: PhotoFilters, progress: PhotoCatalog.Progress?) {
        let reading = progress != nil
        guard selection != selected || reading != loading else { return }
        selected = selection
        loading = reading
        let fields = PhotoFilterChoices.Field.allCases
        let names = fields.flatMap { field in selection[keyPath: field.selection].sorted().map(field.title) }
        let active = !selection.isEmpty
        let symbol = reading ? "clock" : (active ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease")
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        button.contentTintColor = active || reading ? .controlAccentColor : .labelColor
        if reading {
            button.title = L("补读中")
        } else if let name = names.first {
            let width = (name as NSString).size(withAttributes: [.font: button.font ?? NSFont.systemFont(ofSize: 13)]).width
            button.title = names.count == 1 && width <= 47 ? name : L("筛选 %@", String(names.count))
        } else {
            button.title = L("筛选")
        }
        let detail = active ? names.joined(separator: L("、")) : L("筛选")
        button.toolTip = reading ? L("正在补读拍摄信息") : detail
        button.setAccessibilityLabel(active ? L("筛选，") + detail : L("筛选"))
        menuFormRepresentation?.title = active ? L("筛选（%@）…", String(names.count)) : L("筛选…")
    }
}

final class SortToolbarItem: ToolbarMenuItem {
    override var widthSamples: [String] { SortKey.allCases.map(\.shortTitle) }
    private let onSelectKey: (SortKey) -> Void
    private let onSelectDirection: (Bool) -> Void
    private(set) var currentKey: SortKey = .name
    private(set) var currentAscending = true

    init(_ identifier: NSToolbarItem.Identifier, onSelectKey: @escaping (SortKey) -> Void,
         onSelectDirection: @escaping (Bool) -> Void) {
        self.onSelectKey = onSelectKey
        self.onSelectDirection = onSelectDirection
        super.init(itemIdentifier: identifier)
        installMenu(title: L("排序"), width: 82)
        button.imagePosition = .imageTrailing
    }

    func apply(sortKey: SortKey, ascending: Bool) {
        guard sortKey != currentKey || ascending != currentAscending || button.image == nil else { return }
        currentKey = sortKey
        currentAscending = ascending
        button.title = sortKey.shortTitle
        button.image = NSImage(systemSymbolName: ascending ? "arrow.up" : "arrow.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .medium))
        updateMenu(buildMenu())
        let name = sortKey.title + L("、") + (ascending ? L("升序") : L("降序"))
        button.toolTip = L("按%@排序", name)
        button.setAccessibilityLabel(L("排序，") + name)
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu(title: L("排序"))
        for key in SortKey.allCases {
            let item = NSMenuItem(title: key.title, action: #selector(keyPicked(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = key.rawValue
            item.state = (key == currentKey) ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let asc = NSMenuItem(title: L("升序"), action: #selector(directionPicked(_:)), keyEquivalent: "")
        asc.target = self
        asc.tag = 1
        asc.state = currentAscending ? .on : .off
        menu.addItem(asc)
        let desc = NSMenuItem(title: L("降序"), action: #selector(directionPicked(_:)), keyEquivalent: "")
        desc.target = self
        desc.tag = 0
        desc.state = !currentAscending ? .on : .off
        menu.addItem(desc)
        return menu
    }

    @objc private func keyPicked(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? Int,
              let key = SortKey(rawValue: raw) else { return }
        onSelectKey(key)
    }

    @objc private func directionPicked(_ sender: NSMenuItem) {
        onSelectDirection(sender.tag == 1)
    }
}

/// Navigation enablement follows the history the app actually holds, so AppKit asks rather than
/// the app pushing `isEnabled` values at items it may not even have built yet.
extension BrowserController: NSToolbarItemValidation {
    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        switch item.itemIdentifier {
        case .navigationBack:
            return canGoBack
        case .navigationForward:
            return canGoForward
        default:
            return true
        }
    }
}

// MARK: - Interactive detail presentation

private extension BrowserController {
    func catchReturn(opening: Bool, pull: Bool, at point: CGPoint? = nil) -> Bool {
        guard let held = returningDetail, held.opening == opening, (held.pull != nil) == pull,
              held.hostSize == contentHost.bounds.size, held.selection == session.selection,
              session.item(at: held.index) == held.item, let transition, transition.isInteractive,
              transition.item == held.item else { return false }
        if let point, !transition.current.source.frame.contains(contentHost.convert(point, from: nil)) {
            return false
        }
        detailReturn.stop()
        returningDetail = nil
        detailGesture = held
        return true
    }

    func handlePullDown(_ offset: CGPoint, phase: NSEvent.Phase) {
        if phase.contains(.began), !catchReturn(opening: false, pull: true) {
            guard viewMode == .single, canvas.zoom == 1, canvas.bounds.height > 0,
                  let index = session.selection.first, let item = session.item(at: index),
                  item.isPhoto, !transitioningMode, detailGesture == nil else { return }
            cancelDetailGesture()
            transition?.finish()
            let gesture = DetailGesture(item: item, index: index, opening: false,
                selection: session.selection, point: .zero, hostSize: contentHost.bounds.size,
                active: true, pull: DetailPull(offset: offset, height: canvas.bounds.height))
            detailGesture = gesture
            beginDetailGesture(gesture)
        }
        guard var gesture = detailGesture, let pull = gesture.pull else { return }
        guard viewMode == .single, canvas.zoom == 1, canvas.bounds.height == pull.height,
              gesture.hostSize == contentHost.bounds.size, gesture.item == session.item(at: gesture.index),
              gesture.selection == session.selection else { cancelDetailGesture(); return }
        if !phase.contains(.cancelled) { gesture.pull?.offset = offset }
        updateDetailGesture(gesture, phase: phase)
    }

    func handleMagnification(_ event: NSEvent, owner: BrowserGestures.Region) {
        let phase = event.phase
        let point = event.locationInWindow
        let opening = owner == .grid
        func zoom(_ phase: NSEvent.Phase, _ delta: CGFloat, at point: CGPoint) {
            if opening { gridController.magnify(phase: phase, delta: delta, at: point) }
            else { canvas.magnify(phase: phase, delta: delta, at: point) }
        }
        if phase.isEmpty || (phase.contains(.began) && !catchReturn(opening: opening, pull: false, at: point)) {
            cancelDetailGesture()
            historySwipe.cancel()
            transition?.finish()
            canvas.cancelScrolling()
            let index = opening ? gridController.expansionTarget(at: point)
                                : (canvas.zoom == 1 ? session.selection.first : nil)
            if !phase.isEmpty, let index, let item = session.item(at: index), !item.isDirectory {
                detailGesture = DetailGesture(item: item, index: index, opening: opening, selection: session.selection,
                                          point: point, hostSize: contentHost.bounds.size)
            }
        }
        guard var gesture = detailGesture else { zoom(phase, event.magnification, at: point); return }
        guard gesture.hostSize == contentHost.bounds.size, gesture.item == session.item(at: gesture.index),
              gesture.selection == session.selection, event.magnification.isFinite else {
            cancelDetailGesture()
            return
        }
        if !phase.contains(.cancelled) { gesture.amount += event.magnification }
        if !gesture.active, gesture.travel < -BrowseMagnification.directionSlop {
            // The initial movement belonged to ordinary zoom. Replay the tiny
            // undecided portion once, then leave that owner in place to lift.
            detailGesture = nil
            zoom(.began, gesture.amount, at: gesture.point)
            if phase.isTerminal { zoom(phase, 0, at: point) }
            return
        }
        if !gesture.active, gesture.travel > BrowseMagnification.directionSlop {
            gesture.active = true
            beginDetailGesture(gesture)
        }
        updateDetailGesture(gesture, phase: phase)
    }

    func updateDetailGesture(_ gesture: DetailGesture, phase: NSEvent.Phase) {
        detailGesture = gesture
        if gesture.active { showDetailGesture(gesture) }
        guard phase.isTerminal else { return }
        detailGesture = nil
        guard gesture.active else { return }
        if !phase.contains(.cancelled), gesture.shouldCommit {
            // Existing presentation code samples the hand-driven transition
            // and takes over from that exact frame. Only now can selection,
            // title, player, prefetch or the hidden browser viewport change.
            browsingView.alphaValue = 1
            singleController.view.alphaValue = transition == nil ? 1 : 0
            if gesture.opening { presentDetail(at: gesture.index) }
            else { dismissDetail() }
        } else {
            let resumable = !phase.contains(.cancelled) && transition?.isInteractive == true
            returningDetail = resumable ? gesture.returning(at: 1) : nil
            detailReturn.run(in: contentHost, duration: 0.24, curve: .settle) { [weak self] progress in
                guard let self else { return }
                if resumable { self.returningDetail = gesture.returning(at: 1 - progress) }
                self.showDetailGesture(gesture, remaining: 1 - progress)
                if progress == 1 { self.finishDetailGesture() }
            }
        }
    }

    func beginDetailGesture(_ gesture: DetailGesture) {
        let from: BrowserTransitionSource?
        let to: BrowserTransitionSource?
        if gesture.opening {
            from = browseSource(at: gesture.index)
            guard let image = from?.image, let window else { return }
            let usable = contentHost.bounds.intersection(contentHost.convert(window.contentLayoutRect, from: nil))
            let fit = BrowserTransitionSource.imageRect(for: image, in: usable, fill: false)
            to = BrowserTransitionSource(image: image, frame: fit, imageFrame: fit, cornerRadius: 0)
        } else {
            // A playing movie or Live Photo must keep its current timeline
            // and surface until release. Use a fade when no still is available.
            guard gesture.item.isPhoto, !singleController.isPlayingLivePhoto,
                  let detail = detailSource(gesture.item) else { return }
            from = detail
            if let tile = browseSource(at: gesture.index, fallback: detail.image) {
                to = tile
            } else {
                // Paging can leave the destination offscreen. Do not scroll
                // the hidden browser until dismissDetail has actually committed.
                let small = detail.frame.insetBy(dx: detail.frame.width * 0.24, dy: detail.frame.height * 0.24)
                to = BrowserTransitionSource(image: detail.image, frame: small, imageFrame: small, cornerRadius: 8)
            }
        }
        runTransition(for: gesture.item, from: from, to: to, opening: gesture.opening,
                      opacity: nil, interactive: true)
    }

    func showDetailGesture(_ gesture: DetailGesture, remaining: CGFloat = 1) {
        if let transition, transition.isInteractive {
            if let pull = gesture.pull { transition.hold(pull, remaining: remaining) }
            else { transition.pinch(by: gesture.sizeChange * remaining, at: gesture.point) }
        } else {
            let progress = gesture.pull.map { $0.displacement.y / $0.height } ?? min(1, gesture.sizeChange)
            installed?.view.alphaValue = 1 - 0.35 * progress * remaining
        }
    }

    func cancelDetailGesture() {
        guard !transitioningMode else { return }
        guard detailGesture != nil || detailReturn.isRunning || transition?.isInteractive == true else { return }
        detailGesture = nil
        detailReturn.stop()
        finishDetailGesture()
    }

    func finishDetailGesture() {
        returningDetail = nil
        if transition?.isInteractive == true { transition?.finish() }
        installed?.view.alphaValue = 1
    }
}

// MARK: - System Quick Look gestures

private extension BrowserController {
    struct ForceClick {
        let row: Int
        let item: MediaItem
        let origin: CGPoint
        let group: IndexSet
        var opened = false
        func contains(_ point: CGPoint) -> Bool { hypot(point.x - origin.x, point.y - origin.y) < 3 }
    }

    func quickLookRow(at point: CGPoint) -> Int? {
        guard window?.attachedSheet == nil, detailGesture == nil, !historySwipe.isTracking,
              !session.browsingSuspended, !filterPopover.isShown, !compactSearch.isShown else { return nil }
        switch gestureRegion(at: point) {
        case .grid:
            if gridController.collection.isTrackingGesture && forceClick == nil { return nil }
            return gridController.quickLookIndex(at: point)
        case .list:
            let table = listController.table
            guard !table.isSelectingFromBlank, table.draggedMedia.isEmpty, let scroll = table.enclosingScrollView else { return nil }
            let local = table.convert(point, from: nil)
            guard BrowserTransitionSource.viewport(of: scroll, in: table).contains(local) else { return nil }
            let row = table.row(at: local)
            return row >= 0 ? row : nil
        case .canvas:
            let surface = singleController.view
            guard !singleController.pager.isTracking, !canvas.isMagnifying,
                  surface.hitTest(contentHost.convert(point, from: nil)) === canvas else { return nil }
            return session.selection.first
        default: return nil
        }
    }

    /// Leave the system pressure configuration intact. Only a primary press
    /// capable of producing pressure events can later reach the second stage.
    func prepareForceClick(_ event: NSEvent) {
        guard event.clickCount == 1, event.associatedEventsMask.contains(.pressure),
              event.modifierFlags.intersection([.shift, .command, .option, .control]).isEmpty,
              let row = quickLookRow(at: event.locationInWindow), let item = session.item(at: row) else { return }
        forceClick = ForceClick(row: row, item: item, origin: event.locationInWindow, group: session.selection)
    }

    func quickLook(at point: CGPoint, flags: NSEvent.ModifierFlags) -> Bool {
        guard flags.intersection([.shift, .command, .option, .control]).isEmpty,
              let row = quickLookRow(at: point), let item = session.item(at: row) else { return false }
        if let press = forceClick {
            guard press.contains(point), press.row == row, press.item == item else { return false }
            if press.opened { return true }
            forceClick?.opened = true
        }
        guard !QuickLookPresenter.shared.isVisible else { return true }
        let group = forceClick?.group ?? session.selection
        // Mouse-up from a force click must not collapse a multi-selection or
        // turn into a file drag. The normal double-click path is unaffected.
        gridController.collection.cancelMarquee()
        canvas.cancelPress()
        if group.count > 1 {
            if viewMode == .list { listController.table.preserveGroupThroughMouseUp(group) }
            session.setSelection(group)
        } else if !session.selection.contains(row) {
            session.select(index: row)
        }
        previewAtPoint(self, row)
        return true
    }
}
