import AppKit
import SwiftUI
import PhotoBrowserCore

/// 主窗口：统一拦截多键鼠标侧键（`buttonNumber == 3` 后退 / `buttonNumber == 4` 前进），
/// 让光标停在照片墙、列表、大图、侧边栏或信息栏任意位置时按侧键都能直接返回/前进。
private final class BrowserWindow: NSWindow {
    var onSideButtonNavigate: ((Int) -> Void)?

    override func sendEvent(_ event: NSEvent) {
        if attachedSheet == nil {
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

/// A directory browser and a temporary detail presentation in the same window.
final class BrowserController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    let session = BrowserSession()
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
    private let statusBar = NSView()
    private let statusSeparator = Theme.separatorLine()
    private lazy var browsingToolbar = buildToolbar(detail: false)
    private lazy var detailToolbar = buildToolbar(detail: true)
    private let detailTitle = DetailTitleView(frame: .zero)
    private var transition: DetailTransition?
    private var transitioningMode = false
    private var inputMonitor: Any?
    private var statusClearToken: UInt64 = 0
    private let byteFormatter = ByteCountFormatter()
    private let searchField = NSSearchField()
    private let compactSearch = NSPopover()
    private var activeTextEditor: NSTextView? {
        (NSApp.keyWindow?.firstResponder as? NSTextView) ?? (window?.firstResponder as? NSTextView)
    }
    private let filterPopover = NSPopover()
    private let filterChoices = PhotoFilterChoices()
    private var liveBadgeRevision = 0
    private let pathControl = FolderAddressBar()
    private var lastDisplayedDirectory: URL?
    private var backHistory: [URL] = []
    private var forwardHistory: [URL] = []
    private var browseMode: ViewMode = .grid
    private var selectionBeforePreview: (directory: URL?, urls: Set<URL>)?
    private var metadataActionID = 0
    private var isCheckingTrash = false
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

    init() {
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

    /// Showing a window lets AppKit re-fit it to the content view's fitting size, so the
    /// intended frame is re-applied immediately afterwards.
    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        claimUsableFrame()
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
        transition?.finish()
        singleController.stopMediaPlayback()
        session.photoCatalog.cancelInspection()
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

    /// Restores a previously saved frame when it still fits the screen and is wide enough,
    /// otherwise applies the preferred size. Called before the window is shown, so the user
    /// never sees it jump.
    func claimUsableFrame() {
        guard let window else { return }
        let visible = (window.screen ?? NSScreen.main)?.visibleFrame
        let cap = visible.map {
            NSSize(width: min(Self.openingSize.width, $0.width - 40),
                   height: min(Self.openingSize.height, $0.height - 40))
        } ?? Self.openingSize
        var frame = window.frame
        if let saved = UserDefaults.standard.string(forKey: Self.frameDefaultsKey) {
            let restored = NSRectFromString(saved)
            if restored.width >= Self.minimumUsableSize.width, restored.height >= Self.minimumUsableSize.height,
               visible.map({ $0.intersects(restored) }) ?? true {
                frame = restored
            } else {
                frame.size = cap
            }
        } else {
            frame.size = cap
        }
        frame.size.width = min(max(frame.size.width, Self.minimumUsableSize.width), cap.width)
        frame.size.height = min(max(frame.size.height, Self.minimumUsableSize.height), cap.height)
        if let visible {
            frame.origin.x = min(max(visible.minX, frame.origin.x), max(visible.minX, visible.maxX - frame.width))
            frame.origin.y = min(max(visible.minY, frame.origin.y), max(visible.minY, visible.maxY - frame.height))
            if !visible.intersects(frame) {
                frame.origin = NSPoint(x: visible.midX - frame.width / 2, y: visible.midY - frame.height / 2)
            }
        }
        if window.frame != frame { window.setFrame(frame, display: false) }
        saveFrame()
        NotificationCenter.default.addObserver(self, selector: #selector(saveFrame),
            name: NSWindow.didResizeNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(saveFrame),
            name: NSWindow.didMoveNotification, object: window)
    }

    @objc private func saveFrame() {
        transition?.finish()
        guard let window else { return }
        UserDefaults.standard.set(NSStringFromRect(window.frame), forKey: Self.frameDefaultsKey)
    }

    deinit {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let inputMonitor { NSEvent.removeMonitor(inputMonitor) }
        NotificationCenter.default.removeObserver(self)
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
        } else if session.filters.hasMetadata && session.photoCatalog.pendingCount > 0 {
            showFilters()
        } else if !session.filters.isEmpty {
            session.filters = PhotoFilters()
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
            title = L("文件夹不可用"); action = L("重试")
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
        session.cancelAddressCheck()
        let previous = session.directory
        guard let folder = FolderAddressBar.destination(for: text, relativeTo: previous) else {
            reportAddressError(L("请输入文件夹路径。网络卷请先挂载。"))
            return
        }
        pathControl.showError(nil)
        setStatus(L("正在检查路径…"), .opening)
        session.loadAddress(folder) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success:
                self.recordNavigation(from: previous, to: folder)
                if previous?.path != folder.path { self.searchField.stringValue = "" }
                if !AppDelegate.isRunningTests { AppPreferences.lastOpenedDirectoryPath = folder.path }
                self.sidebar.selectDirectory(folder)
                self.directoryWatcher.watch(folder)
                self.pathControl.finishEditing()
                self.switchMode(self.browseMode)
                self.focusContent()
            case .failure(let error):
                self.reportAddressError(Self.addressErrorMessage(error))
            }
        }
    }

    private func reportAddressError(_ message: String) {
        pathControl.showError(message)
        setStatus(message, .error)
    }

    private static func addressErrorMessage(_ error: Error) -> String {
        let error = error as NSError
        switch (error.domain, error.code) {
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

        statusBar.addSubview(pathControl)
        statusBar.addSubview(rightStatusStack)
        NSLayoutConstraint.activate([
            pathControl.leadingAnchor.constraint(equalTo: statusBar.leadingAnchor, constant: 10),
            pathControl.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
            pathControl.heightAnchor.constraint(equalToConstant: 22),
            pathControl.trailingAnchor.constraint(equalTo: rightStatusStack.leadingAnchor, constant: -12),
            rightStatusStack.trailingAnchor.constraint(equalTo: statusBar.trailingAnchor, constant: -14),
            rightStatusStack.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor)
        ])
    }

    /// The selection and the effective allocation are separate. A pressure event
    /// never writes defaults, changes the draft, or clears the disk cache.
    func applyMemoryBudget() {
        let budget = ThumbnailMemoryStore.memoryBudget(defaults: .standard, pressure: memoryPressureLevel)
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
            ThumbnailMemoryStore.shared.removeAll()
            VideoPosterStore.shared.removeAll()
        }
        pipeline.setMemoryPressure(level)
        gridController.setMemoryPressure(level)
        listController.thumbnails.setMemoryPressure(level)
        SettingsWindowController.shared.memoryPressureChanged(level)
    }

    private func wire() {
        memoryPressureMonitor = MemoryPressureMonitor { [weak self] level in
            self?.updateMemoryPressure(level)
        }
        inputMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify, .leftMouseDown, .rightMouseDown]) { [weak self] event in
            if let self, event.window === self.window, self.transition != nil,
               self.contentHost.bounds.contains(self.contentHost.convert(event.locationInWindow, from: nil)) {
                self.transition?.finish()
            }
            return event
        }
        inspector.onReload = { [weak self] in self?.reloadExif() }
        inspector.onMetadataLoaded = { [weak self] item, metadata in
            guard item.isPhoto else { return }
            self?.session.mergeMetadata(PhotoMetadata(exif: metadata), for: item)
        }
        session.onMetadataChange = { [weak self] in
            guard let self else { return }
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
        gridController.browser = self
        listController.browser = self
        singleController.browser = self
        session.onChange = { [weak self] in self?.refreshUI() }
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
        pathControl.onCopy = { [weak self] in self?.setStatus(L("已复制当前路径")) }
        sidebar.onSelect = { [weak self] url in
            guard let self else { return }
            self.switchMode(self.browseMode)
            self.open(url)
        }
        sidebar.onTransfer = nil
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
        inspector.previewImageProvider = { [weak self] item in
            guard let self else { return nil }
            if let index = self.session.selection.first, self.session.item(at: index)?.url == item.url {
                if let gridHit = self.gridController.thumbnails.preview(at: index, matching: item)?.image {
                    return gridHit
                }
            }
            if let shared = ThumbnailMemoryStore.shared.preview(
                url: item.url,
                version: (item.size, item.modifiedInterval),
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
            self.syncZoomSelection()
            if self.canvas.zoom > 1 {
                self.setStatus(text)
            }
        }
        singleController.onExitPreview = { [weak self] in
            guard let self, self.viewMode == .single else { return }
            self.switchMode(self.browseMode)
            self.focusContent()
        }
        singleController.backdropProvider = { [weak self] index, item in
            guard let self else { return nil }
            if self.session.item(at: index)?.url == item.url,
               let gridHit = self.gridController.thumbnails.preview(at: index, matching: item)?.image {
                return gridHit
            }
            if let sharedHit = ThumbnailMemoryStore.shared.preview(
                url: item.url,
                version: (item.size, item.modifiedInterval),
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
        // ImageCanvas is still the first responder for the single-photo mode, so its own
        // key handling (方向键、空格、Esc）stays intact; the monitor only covers the list and grid
        // modes — plus Delete, which moves the selection to the Trash in every mode so it matches
        // what the 浏览 menu says.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            guard event.window === self.window else { return event }
            if self.window?.firstResponder is NSTextView || self.window?.attachedSheet != nil { return event }
            if self.viewMode == .list, self.listController.table.isSelectingFromBlank {
                if event.keyCode == 53 { self.listController.table.cancelBlankSelection() }
                return nil
            }
            if event.keyCode == 49, event.isARepeat,
               event.modifierFlags.intersection([.command, .control, .option]).isEmpty { return nil }
            if event.keyCode == 53, FileOperations.shared.isRunning {
                FileOperations.shared.cancel()
                self.setStatus(L("正在取消…"), .cancelling)
                return nil
            }
            // ⌥Delete =「立即删除…」，和右键菜单里那一项同一个动作。
            if event.keyCode == 51 || event.keyCode == 117,
               event.modifierFlags.contains(.option),
               event.modifierFlags.intersection([.command, .control]).isEmpty {
                self.deletePermanently()
                return nil
            }
            let canvasHasFocus = self.viewMode == .single && self.window?.firstResponder === self.canvas
            if canvasHasFocus, event.keyCode != 51, event.keyCode != 117 { return event }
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

    /// 正在看的目录被改动了（FSEvents 推来的）：重读这一层，选择照旧保留。
    ///
    /// 规矩：自己正在枚举或正在搬文件时先让路——那两条路结束后本来就会刷新，中途插一次重读会
    /// 让选中和进度条跳掉。重读走 `trustingCache: false`：事件已经说明目录变了，不该再被 30 秒
    /// 保鲜期挡住（它只多花一次目录 mtime 的 stat，mtime 没动就直接用缓存清单）。
    private func watchedDirectoryChanged() {
        guard let folder = session.directory, folder == directoryWatcher.watched else { return }
        guard !session.isLoading, !FileOperations.shared.isRunning else { return }
        session.refresh(trustingCache: false)
    }

    /// 插上、拔掉或改名一块盘：侧栏的卷列表立刻跟上；正在看的目录若就在这块盘上，跟着说清楚。
    ///
    /// 以前侧栏只在“打开某个目录”时重建，所以新挂载的盘要等你随手点开一个文件夹才出现，
    /// 拔掉的盘还留在那儿。挂载通知是系统推的，没有任何目录扫描。
    @objc private func volumesChanged(_ notification: Notification) {
        sidebar.reload()
        guard let folder = session.directory else { return }
        let volume = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
        // `realpath` 与挂载路径存活检查放到后台队列，绝不在主线程碰可能正处于掉线边缘的挂载点。
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            if let volume {
                let volumePath = volume.canonicalFilePath
                let folderPath = folder.canonicalFilePath
                guard folderPath == volumePath || folderPath.hasPrefix(volumePath + "/") else { return }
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
        listController.setLoadingAllowed(installed === listController)
        gridController.setLoadingAllowed(installed === gridController)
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
            control.setEnabled(canvas.zoom < 7.99, forSegment: 1)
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
        let folder = folder.standardizedFileURL
        if viewMode == .single, session.directory != nil {
            dismissDetail(animated: false)
        }
        transition?.finish()
        recordNavigation(from: session.directory, to: folder)
        loadFolder(folder)
    }

    private func recordNavigation(from previous: URL?, to folder: URL) {
        if let previous, previous.path != folder.path {
            backHistory.append(previous)
            forwardHistory.removeAll()
        }
    }

    private func loadFolder(_ folder: URL) {
        AppDelegate.cancelPendingOpen()
        selectionBeforePreview = nil
        if session.directory?.standardizedFileURL != folder.standardizedFileURL {
            gridController.cancelPendingWorkForNavigation()
            searchField.stringValue = ""
            session.searchText = ""
        }
        if !AppDelegate.isRunningTests {
            AppPreferences.lastOpenedDirectoryPath = folder.standardizedFileURL.path
        }
        sidebar.selectDirectory(folder)
        // 只盯这一个目录；换目录时旧的监听随之停掉。
        directoryWatcher.watch(folder)
        statusKind = .opening
        session.load(folder)
        if session.isLoading {
            setStatus(L("正在打开 %@…", folder.lastPathComponent), .opening)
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
        session.refresh(trustingCache: false, forceRescan: true)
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
                alert.messageText = L("重建「%@」的缓存？", directory.lastPathComponent)
                let size = stats.bytes > 0 ? " (\(Self.byteText(stats.bytes)))" : ""
                alert.informativeText = L("将清除此文件夹及其子文件夹的缩略图与拍摄信息缓存%@和目录清单，再重新读取。原文件不受影响。", size)
                alert.addButton(withTitle: L("取消"))
                alert.addButton(withTitle: L("清除并重建")).hasDestructiveAction = true
                alert.beginSheetModal(for: window) { [weak self] response in
                    guard response == .alertSecondButtonReturn else { return }
                    self?.performHardRefresh(directory)
                }
            }
        }
    }

    func clearCachedPreviews() {
        session.photoCatalog.cancelInspection()
        ThumbnailMemoryStore.shared.removeAll()
        VideoPosterStore.shared.removeAll()
        MetadataStore.shared.clear()
        gridController.clearCachedPreviews()
        listController.clearCachedPreviews()
        singleController.clearCachedPreviews()
        if !inspectorVisible { inspector.invalidateCachedContent() }
    }

    private func performHardRefresh(_ directory: URL) {
        isRefreshingCache = true
        if session.directory == directory {
            clearCachedPreviews()
            if inspectorVisible { inspector.invalidateCachedContent() }
        }
        setStatus(L("正在清理缓存…"), .busy)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let removed = ThumbnailCache.shared.purgeSubtree(of: directory)
            let indexes = DirectoryIndexCache.shared.purgeSubtree(of: directory)
            DispatchQueue.main.async {
                guard let self else { return }
                self.isRefreshingCache = false
                if self.session.directory == directory {
                    self.reloadFolder()
                }
                if let error = (removed.failures + indexes.failures).first {
                    self.setStatus(L("部分缓存清理失败：%@", error), .error)
                } else if self.session.directory != directory {
                    self.setStatus(L("已清理「%@」的缓存", directory.lastPathComponent))
                }
            }
        }
    }

    private static func byteText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    @objc func openSettings() {
        SettingsWindowController.shared.show(browser: self)
    }

    @objc func showOnboarding() {
        SettingsWindowController.shared.showOnboarding()
    }

    @objc func goUp() {
        guard let current = session.directory else { return }
        let parent = current.deletingLastPathComponent()
        guard parent.path != current.path, parent.path != "/" || current.path != "/" else { return }
        switchMode(browseMode)
        open(parent)
    }

    private func canPreview(_ item: MediaItem) -> Bool {
        item.isPhoto || item.isNativelyPlayableVideo || (!item.isDirectory && item.kind == .audio)
    }

    /// Double-click and Open use the same entry. Only explicit Open With or a
    /// type without a built-in viewer should launch another application.
    func activateItem(_ item: MediaItem) {
        guard let index = session.index(of: item.url), session.item(at: index) == item else { return }
        if item.isDirectory {
            open(item.url)
        } else if canPreview(item) {
            presentDetail(at: index)
        } else {
            NSWorkspace.shared.open(item.url)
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
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.open(urls, withApplicationAt: application,
                                configuration: NSWorkspace.OpenConfiguration()) { [weak self] _, error in
            guard let error else { return }
            DispatchQueue.main.async {
                self?.setStatus(L("无法用所选应用打开：%@", error.localizedDescription), .error)
            }
        }
    }

    // MARK: - 自己的文件操作（剪切／拷贝／粘贴／删除）

    /// 剪切：进自己的文件剪贴板（同时在系统剪贴板里放一份文件 URL，别的 App 也能粘）。
    @objc func cutSelection() {
        if let editor = activeTextEditor { editor.cut(nil); return }
        let items = session.selectedItems
        guard !items.isEmpty else { return }
        guard FileClipboard.shared.cut(items: items) else {
            setStatus(L("无法写入剪贴板"), .error)
            return
        }
        setStatus(L("已剪切 %@ 项", String(items.count)))
    }

    /// 编辑菜单的 ⌘V：文本框里粘文字，否则粘文件。
    @objc func pasteSelection() {
        if let editor = activeTextEditor { editor.paste(nil); return }
        paste(move: false)
    }

    /// 空白处右键的「粘贴项目」；按住 ⌥ 时菜单项换成「移动粘贴项目」。
    @objc func pasteItems() { paste(move: false) }
    @objc func movePastedItems() { paste(move: true) }

    private func paste(move: Bool) {
        guard let directory = session.directory, !FileOperations.shared.isRunning else { return }
        let pending = FileClipboard.shared.pending
        let moving = move || pending.move
        let urls = pending.urls.filter {
            !moving || $0.deletingLastPathComponent().standardizedFileURL != directory.standardizedFileURL
        }
        guard !urls.isEmpty else { setStatus(L("没有可粘贴的项目")); return }
        let changeCount = pending.changeCount
        runFileJob(.transfer(destination: directory, move: moving), urls: urls, expectedItems: pending.items, verb: moving ? L("移动") : L("拷贝")) { outcome in
            if moving { FileClipboard.shared.didMove(outcome.done, from: changeCount) }
        }
    }

    private func runFileJob(_ job: FileOperations.Job, urls: [URL], expectedItems: [MediaItem], verb: String,
                            completion: ((FileOperations.Outcome) -> Void)? = nil) {
        guard !urls.isEmpty, !FileOperations.shared.isRunning else { return }
        FileOperations.shared.run(job, urls: urls, expectedItems: expectedItems, progress: { [weak self] text in
            if self?.statusKind != .cancelling { self?.setStatus(text, .busy) }
        }, completion: { [weak self] outcome in
            defer { completion?(outcome) }
            guard let self else { return }
            let current = self.session.directory?.standardizedFileURL
            let sourceVisible = urls.contains { $0.deletingLastPathComponent().standardizedFileURL == current }
            switch job {
            case .transfer(let destination, let move):
                if destination.standardizedFileURL == current || (move && sourceVisible) {
                    self.reloadFolder()
                }
            case .trash, .delete:
                if sourceVisible {
                    self.session.forget(outcome.done)
                    self.reloadFolder()
                }
            }
            self.setStatus(outcome.summary(verb: verb), outcome.failed.isEmpty ? .notice : .error)
        })
    }

    private func quickLookSelectionPayload() -> (urls: [URL], startIndex: Int)? {
        let selected = session.selectedItems.map(\.url)
        guard !selected.isEmpty else { return nil }
        if selected.count > 1 {
            let start = (session.current?.url).flatMap { selected.firstIndex(of: $0) } ?? 0
            return (selected, start)
        }
        let all = session.items.map(\.url)
        guard let current = selected.first, let idx = all.firstIndex(of: current) else {
            return (selected, 0)
        }
        return (all, idx)
    }

    /// 右键与菜单「快速查看」：弹系统 Quick Look 面板，不自己画预览。
    @objc func showQuickLook() {
        guard let payload = quickLookSelectionPayload() else { return }
        QuickLookPresenter.shared.show(payload.urls, startingAt: payload.startIndex, browser: self)
    }

    /// 右键「显示简介」与菜单「文件 → 显示简介」：支持单文件、文件夹、多选汇总及修改该文件类型的默认打开应用。
    @objc func showFileInfo() {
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
        guard let directory = session.directory else { return }
        FileInfoWindowController.shared.showCurrentDirectory(
            directory, items: session.unfilteredItems, volume: session.volume, browser: self)
    }

    func reportStatusFromAuxiliaryWindow(_ text: String) {
        setStatus(text)
    }

    @objc func revealInFinder() {
        let urls = session.selectedItems.map(\.url)
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    /// 移到废纸篓：回收站位置在后台探测（不在主线程碰 SMB 的 `.Trashes`），
    /// 卷上没有回收站（多数 SMB）时不假装成功，先把能进的送进去，再问一次要不要直接删掉剩下的。
    @objc func moveToTrash() {
        let targets = deletionItems
        let urls = targets.map(\.url)
        guard !urls.isEmpty, !isCheckingTrash, !FileOperations.shared.isRunning else { return }
        isCheckingTrash = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var withTrash: [MediaItem] = []
            var withoutTrash: [MediaItem] = []
            var volumeTrashCache: [String: Bool] = [:]
            for item in targets {
                let url = item.url
                let dirKey = url.deletingLastPathComponent().standardizedFileURL.path
                let hasTrash: Bool
                if let cached = volumeTrashCache[dirKey] {
                    hasTrash = cached
                } else {
                    let found = FileOperations.trashDirectory(for: url) != nil
                    volumeTrashCache[dirKey] = found
                    hasTrash = found
                }
                if hasTrash { withTrash.append(item) } else { withoutTrash.append(item) }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.isCheckingTrash = false
                guard !FileOperations.shared.isRunning, self.deletionItems == targets else { return }
                guard !withTrash.isEmpty else { return self.askToDelete(withoutTrash, noTrash: true) }
                self.runFileJob(.trash, urls: withTrash.map(\.url), expectedItems: withTrash, verb: L("移到废纸篓")) { [weak self] outcome in
                    if !outcome.cancelled { self?.askToDelete(withoutTrash, noTrash: true) }
                }
            }
        }
    }

    var deletionTargets: [URL] { deletionItems.map(\.url) }

    private var deletionItems: [MediaItem] {
        if viewMode == .single {
            guard let item = session.current, !item.isDirectory else { return [] }
            return [item]
        }
        return session.selectedItems
    }

    @objc func deletePermanently() {
        guard !isCheckingTrash, !FileOperations.shared.isRunning else { return }
        askToDelete(deletionItems)
    }

    private func askToDelete(_ targets: [MediaItem], noTrash: Bool = false) {
        let urls = targets.map(\.url)
        guard let window, !urls.isEmpty else { return }
        let alert = NSAlert()
        let target = urls.count == 1 ? L("「%@」", urls[0].lastPathComponent) : L("这 %@ 项", String(urls.count))
        alert.messageText = L("永久删除%@？", target)
        alert.informativeText = noTrash
            ? L("此位置没有可用的废纸篓。删除后无法恢复。")
            : L("不会移到废纸篓。删除后无法恢复。")
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("取消"))
        alert.addButton(withTitle: L("永久删除")).hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertSecondButtonReturn else { return }
            self?.runFileJob(.delete, urls: urls, expectedItems: targets, verb: L("删除"))
        }
    }

    @objc func renameSelection() {
        guard let item = session.current, let window else { return }
        let alert = NSAlert()
        alert.messageText = L("重命名")
        alert.informativeText = item.name
        alert.addButton(withTitle: L("重命名"))
        alert.addButton(withTitle: L("取消"))
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = item.name
        alert.accessoryView = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.session.renameInBackground(item, to: field.stringValue)
        }
    }

    @objc func newFolder() {
        guard let directory = session.directory, let window else { return }
        let alert = NSAlert()
        alert.messageText = L("新建文件夹")
        alert.addButton(withTitle: L("创建"))
        alert.addButton(withTitle: L("取消"))
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = L("未命名文件夹")
        alert.accessoryView = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.session.createFolderInBackground(named: field.stringValue, in: directory)
        }
    }

    @objc func copyFilePaths() {
        let paths = session.selectedItems.map(\.url.path)
        guard !paths.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.setString(paths.joined(separator: "\n"), forType: .string) else {
            setStatus(L("无法写入剪贴板"), .error)
            return
        }
        setStatus(L("已拷贝 %@ 条路径", String(paths.count)))
    }

    /// Entry point used by drag-and-drop and by the sidebar.
    ///
    /// 以前这里只提示「请在访达中管理文件」；现在文件操作已经实现，就真的拷／移进去，
    /// 走 `FileManager`，和访达拖放的结果一致（同名不覆盖，自动加序号）。
    func transferFiles(_ urls: [URL], to destination: URL, move: Bool) {
        guard !urls.isEmpty else { return }
        runFileJob(.transfer(destination: destination, move: move), urls: urls, expectedItems: session.selectedItems, verb: move ? L("移动") : L("拷贝"))
    }

    @objc func copySelection() {
        if let editor = activeTextEditor { editor.copy(nil); return }
        let items = session.selectedItems
        guard !items.isEmpty else { return }
        guard FileClipboard.shared.copy(items: items) else {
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
        }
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

    /// ⌘+ / ⌘- / ⌘0 mean two different things depending on the mode: on the wall they step the
    /// tile size through its fixed range, and in the single-photo view they scale the photo.
    private func zoomWall(by steps: Int) {
        transition?.finish()
        switch viewMode {
        case .grid:
            guard steps != 0 else {
                // ⌘0 restores the default wall, the way it restores the photo's fit.
                gridController.setZoom(.five)
                setStatus(gridController.zoomDescription)
                return
            }
            gridController.stepZoom(steps)
            setStatus(gridController.zoomDescription)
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
        guard session.selection.count == 1, let item = session.current, !item.isDirectory else { return nil }
        return item
    }

    @objc func copyExif() {
        copySelectedMetadata(to: .general)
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
        let stamp = (size: item.size, modified: item.modifiedInterval)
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
            MetadataStore.shared.requestRaw(for: item.url, stamp: stamp) { receive($0, nil) }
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
        let field = NSSearchField(frame: NSRect(x: 12, y: 11, width: 240, height: 26))
        configureSearchField(field)
        popup.view.addSubview(field)
        compactSearch.contentViewController = popup
        showPopover(compactSearch, for: .photoSearch)
        field.window?.makeFirstResponder(field)
    }

    @objc func selectAllItems() {
        if let editor = activeTextEditor { editor.selectAll(nil); return }
        if viewMode != .single { session.selectAll() }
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
        viewMode = mode
        browseMode = mode
        refreshUI(force: true)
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

    private func presentDetail(at index: Int?) {
        guard viewMode != .single else { return }
        QuickLookPresenter.shared.closeIfVisible()
        let item = index.flatMap(session.item(at:))
        let reversal = transition?.itemURL == item?.url ? transition?.current : nil
        transition?.finish()
        let from = reversal?.source ?? index.flatMap { browseSource(at: $0) }
        if session.selection.count > 1, let index, session.selection.contains(index) {
            selectionBeforePreview = (session.directory, Set(session.selectedItems.map(\.url)))
        } else {
            selectionBeforePreview = nil
        }
        transitioningMode = true
        defer { transitioningMode = false }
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
        let reversal = transition?.itemURL == item?.url ? transition?.current : nil
        let from = reversal?.source ?? item.flatMap { detailSource($0) }
        transition?.finish()
        transitioningMode = true
        defer { transitioningMode = false }
        var restored = session.selection
        if let saved = selectionBeforePreview, saved.directory == session.directory {
            let matches = IndexSet(session.items.indices.filter { saved.urls.contains(session.items[$0].url) })
            if !matches.isEmpty { restored = matches }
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
        let showing = mode == .single
        window?.titleVisibility = showing ? .hidden : .visible
        window?.toolbar = showing ? detailToolbar : browsingToolbar
        if showing {
            window?.representedURL = nil
        } else {
            window?.title = session.directory?.lastPathComponent ?? "RawGlance"
        }
        updateStatusVisibility()
    }

    private func runTransition(for item: MediaItem?, from: BrowserTransitionSource?,
                               to: BrowserTransitionSource?, opening: Bool, opacity: Float?) {
        let browser = browsingView
        guard let item, let from, let to, window?.isVisible == true,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              !contentHost.bounds.isEmpty else {
            browser.isHidden = opening
            return
        }
        browser.isHidden = false
        if opening { singleController.view.alphaValue = 0 }
        let effect = DetailTransition(host: contentHost, url: item.url, from: from, to: to,
                                      opening: opening, opacity: opacity) { [weak self] in
            guard let self else { return }
            self.singleController.view.alphaValue = 1
            self.browsingView.isHidden = self.viewMode == .single
            self.transition = nil
        }
        transition = effect
        effect.start()
    }

    private func updateDetailTitle() {
        guard viewMode == .single else { return }
        let item = session.current
        let name = item?.name ?? session.directory?.lastPathComponent ?? "RawGlance"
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
        case 51, 117: moveToTrash(); return true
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

    static func titlebarURL(_ folder: URL?, volume: VolumeKind, failed: Bool) -> URL? {
        guard !failed, volume == .local || volume == .removable else { return nil }
        return folder
    }

    func refreshUI(force: Bool = false) {
        if !transitioningMode, let effect = transition, effect.itemURL != session.currentURL {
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
            window?.title = session.directory?.lastPathComponent ?? "RawGlance"
            window?.representedURL = nil
        }
        // Supplying a represented URL makes AppKit synchronously read Finder tags
        // (getxattr) for the titlebar icon. Only opt in after the background scan
        // identifies a local folder. The title and breadcrumbs work on every volume.
        if viewMode != .single, !session.isLoading {
            let iconURL = Self.titlebarURL(session.directory, volume: session.volume, failed: session.loadError != nil)
            if window?.representedURL != iconURL { window?.representedURL = iconURL }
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
            if transitioningMode { window?.layoutIfNeeded() }
            singleController.showSelection()
            updateDetailTitle()
        }
        updateSelectionLabel()
        updateEmptyState()
        if inspectorVisible { inspector.show(item: session.current) }
        if QuickLookPresenter.shared.isVisible {
            if let payload = quickLookSelectionPayload() {
                QuickLookPresenter.shared.syncIfVisible(payload.urls, startingAt: payload.startIndex, browser: self)
            } else {
                QuickLookPresenter.shared.closeIfVisible()
            }
        }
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
        selectionLabel.toolTip = item.url.path
        selectionLabel.isHidden = viewMode == .single
    }

    /// Test hook: what the status bar is showing for the current selection.
    var selectionLabelText: String { selectionLabel.stringValue }

    private func updateStatusVisibility() {
        let detail = viewMode == .single
        pathControl.isHidden = detail
        statusSeparator.isHidden = detail
        statusBar.isHidden = detail && statusLabel.isHidden
    }

    private var statusKind: BrowserSession.StatusKind = .notice

    private func setStatus(_ text: String, _ kind: BrowserSession.StatusKind = .notice) {
        // A folder refresh must not erase the result of a user-initiated file operation.
        let wasDirectory = statusKind == .opening || statusKind == .directory
        if kind == .directoryDone {
            if wasDirectory { setStatus("") }
            return
        }
        if kind == .directory && !wasDirectory && !statusLabel.isHidden { return }
        statusKind = kind
        statusClearToken &+= 1
        let token = statusClearToken
        let isBusy = kind == .opening || kind == .directory || kind == .busy || kind == .cancelling || kind == .metadata
        let isError = kind == .error
        statusLabel.textColor = isError ? .systemRed : .secondaryLabelColor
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
            if !text.isEmpty && !isError {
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
    }

    // MARK: - Menu validation

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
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
        case #selector(copySelection):
            return activeTextEditor != nil || !session.selection.isEmpty
        case #selector(selectAllItems):
            return activeTextEditor != nil || viewMode != .single
        case #selector(hardRefreshFolder):
            return !isRefreshingCache && session.directory != nil && !session.isLoading
        case #selector(moveToTrash), #selector(deletePermanently):
            let count = viewMode == .single ? deletionTargets.count : session.selection.count
            if menuItem.action == #selector(moveToTrash) {
                menuItem.title = count > 1 ? L("将 %@ 项移到废纸篓", String(count)) : L("移到废纸篓")
            }
            return count > 0 && !isCheckingTrash && !FileOperations.shared.isRunning && window?.isKeyWindow == true
        case #selector(openItem): return viewMode != .single && !session.selection.isEmpty
        case #selector(showQuickLook), #selector(copyFilePaths), #selector(revealInFinder):
            return !session.selection.isEmpty
        case #selector(showFileInfo):
            return !session.selection.isEmpty || session.directory != nil
        case #selector(showCurrentFolderInfo):
            return session.directory != nil
        case #selector(renameSelection):
            return session.selection.count == 1
        case #selector(newFolder):
            return session.directory != nil
        case #selector(cutSelection):
            return activeTextEditor != nil || !session.selection.isEmpty
        case #selector(pasteSelection), #selector(pasteItems), #selector(movePastedItems):
            return activeTextEditor != nil
                || (session.directory != nil && !FileClipboard.shared.isEmpty)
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
        let field = inserting ? searchField : NSSearchField()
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
