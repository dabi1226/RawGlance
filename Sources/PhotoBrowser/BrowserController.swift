import AppKit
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

/// Window shell: sidebar, toolbar, the three content modes, the EXIFTool inspector and a
/// status bar that reports what the fast paths actually saved.
///
/// The existing class name and the `canvas` / `filmstrip` / `pipeline` / `files` / `index`
/// surface are kept because the standalone test program drives the app through them.
///
/// `canvas`, `filmstrip` and `pipeline` belong to the single-photo view: the shell exposes them
/// so the tests and the menu actions address the same views the user is looking at. Keeping a
/// second, unused copy here meant `canvas.displayedImage` stayed nil while a photo was on screen.
final class BrowserController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    let session = BrowserSession()
    var canvas: ImageCanvas { singleController.canvas }
    var pipeline: PreviewPipeline { singleController.previewPipeline }
    var filmstrip: FilmstripView { singleController.filmstripView }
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
    private var statusClearToken: UInt64 = 0
    private let byteFormatter = ByteCountFormatter()
    private let searchField = NSSearchField()
    private let pathControl = FolderAddressBar()
    private var lastDisplayedDirectory: URL?
    private var backHistory: [URL] = []
    private var forwardHistory: [URL] = []
    private var browseMode: ViewMode = .grid
    private let emptyTitle = Theme.label("打开文件夹，开始浏览", size: 20, weight: .semibold, color: Theme.primaryText)
    private let emptyDetail = Theme.label("从左侧选择位置，或用「文件 → 打开文件夹…」打开照片目录", size: 13)
    private let emptyState = NSStackView()

    private var splitController: BrowserSplitViewController!
    private var viewMode: ViewMode = .grid
    private weak var installed: NSViewController?
    private var keyMonitor: Any?
    /// 当前目录的变更监听：内核推事件，收到才重读这一层，不轮询、不扫整棵库。
    private let directoryWatcher = DirectoryWatcher()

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
        window.toolbar = buildToolbar()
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

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === window, !AppDelegate.isRunningTests else { return true }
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
        guard let window else { return }
        UserDefaults.standard.set(NSStringFromRect(window.frame), forKey: Self.frameDefaultsKey)
    }

    deinit {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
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
        let statusSeparator = Theme.separatorLine()
        contentColumn.addSubview(contentHost)
        contentColumn.addSubview(statusSeparator)
        contentColumn.addSubview(statusBar)
        buildStatusBar()
        buildEmptyState()
        NSLayoutConstraint.activate([
            contentHost.topAnchor.constraint(equalTo: contentColumn.topAnchor),
            contentHost.leadingAnchor.constraint(equalTo: contentColumn.leadingAnchor),
            contentHost.trailingAnchor.constraint(equalTo: contentColumn.trailingAnchor),
            contentHost.bottomAnchor.constraint(equalTo: statusSeparator.topAnchor),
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
    private func buildToolbar() -> NSToolbar {
        let toolbar = NSToolbar(identifier: "PhotoBrowserToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = true
        return toolbar
    }

    private func configureSearchField() {
        searchField.placeholderString = "搜索当前文件夹"
        searchField.target = self
        searchField.action = #selector(searchChanged)
        searchField.sendsSearchStringImmediately = true
        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.font = .systemFont(ofSize: 12.5)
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
        [icon, emptyTitle, emptyDetail].forEach { emptyState.addArrangedSubview($0) }
    }


    func submitAddress(_ text: String) {
        session.cancelAddressCheck()
        let previous = session.directory
        guard let folder = FolderAddressBar.destination(for: text, relativeTo: previous) else {
            reportAddressError("请输入文件夹路径。网络卷请先挂载。")
            return
        }
        pathControl.showError(nil)
        setStatus("正在检查路径…")
        session.loadAddress(folder) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success:
                self.recordNavigation(from: previous, to: folder)
                if previous?.path != folder.path { self.searchField.stringValue = "" }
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
        setStatus(message)
    }

    private static func addressErrorMessage(_ error: Error) -> String {
        let error = error as NSError
        switch (error.domain, error.code) {
        case (NSPOSIXErrorDomain, Int(ENOENT)), (NSCocoaErrorDomain, NSFileReadNoSuchFileError),
             (NSCocoaErrorDomain, NSFileNoSuchFileError):
            return "找不到这个文件夹，请检查路径或确认所在卷已挂载。"
        case (NSPOSIXErrorDomain, Int(ENOTDIR)):
            return "输入的路径不是文件夹。"
        case (NSPOSIXErrorDomain, Int(EACCES)), (NSPOSIXErrorDomain, Int(EPERM)),
             (NSCocoaErrorDomain, NSFileReadNoPermissionError):
            return "没有权限读取这个文件夹。"
        default:
            return "无法打开输入的路径（\(error.localizedDescription)）"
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

    private func wire() {
        gridController.browser = self
        listController.browser = self
        singleController.browser = self
        session.onChange = { [weak self] in self?.refreshUI() }
        session.onStatus = { [weak self] text in self?.setStatus(text) }
        pathControl.onNavigate = { [weak self] url in
            guard let self else { return }
            self.switchMode(self.browseMode)
            self.open(url)
        }
        pathControl.onSubmit = { [weak self] text in self?.submitAddress(text) }
        pathControl.onCancel = { [weak self] in
            guard let self, self.session.cancelAddressCheck() else { return }
            self.setStatus("已取消路径检查")
        }
        pathControl.onCopy = { [weak self] in self?.setStatus("已复制当前路径") }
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
            if let index = self.session.index(of: item.url) {
                if let gridHit = self.gridController.thumbnails.preview(at: index)?.image {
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
            if self.canvas.displayedURL == item.url, let big = self.canvas.displayedImage {
                return big
            }
            return nil
        }
        singleController.onStatus = { [weak self] text in
            guard let self else { return }
            self.syncZoomSelection()
            if text.contains("放大") {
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
               let gridHit = self.gridController.thumbnails.preview(at: index)?.image {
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
               let listHit = self.listController.thumbnails.preview(at: index)?.image {
                return listHit
            }
            return nil
        }
        singleController.onItemShown = { [weak self] item in
            guard let self, self.viewMode == .single, self.inspectorVisible else { return }
            self.inspector.show(item: item)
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
            if self.window?.firstResponder is NSTextView { return event }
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

    /// Only the active mode's view lives in the hierarchy: a hidden grid of thousands of
    /// cells would otherwise keep its layer tree and thumbnails alive for nothing.
    private func install(_ controller: NSViewController) {
        guard installed !== controller else { return }
        installed?.view.removeFromSuperview()
        // NSWindowController is not a view-controller container, so the three mode
        // controllers are owned here and only the active view is parented.
        let view = controller.view
        view.isHidden = false
        view.translatesAutoresizingMaskIntoConstraints = false
        contentHost.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: contentHost.topAnchor),
            view.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
            view.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor)
        ])
        installed = controller
    }

    /// Installs the active mode's view and derives every controller's activity from whether
    /// its view is actually in the window.
    ///
    /// The activity flags used to be applied by a switch over the current mode, which is wrong
    /// as soon as `refreshUI` runs while the mode is changing: the flags ended up describing a
    /// previous mode and the visible grid stayed paused with no thumbnails. Deriving them from
    /// the view hierarchy makes the state impossible to get out of step.
    /// Switches which view is installed, in an order that matters:
    ///
    /// 1. install the view (and hand it the file list, so its thumbnail pipeline has work);
    /// 2. only then decide which view is allowed to load.
    ///
    /// Activating first and loading second left the grid paused: the pipeline was switched on
    /// while it still had no files, and the later reset/reload decided otherwise. Deriving the
    /// flags from the view hierarchy keeps them correct no matter how often `refreshUI` runs.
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
        guard let content = window?.contentView else { return }
        func isVisible(_ controller: NSViewController) -> Bool {
            var ancestor = controller.view.superview
            while let current = ancestor {
                if current === content { return true }
                ancestor = current.superview
            }
            return false
        }
        listController.setLoadingAllowed(isVisible(listController))
        gridController.setLoadingAllowed(isVisible(gridController))
        singleController.setThumbnailsAllowed(isVisible(singleController))
    }

    @objc func setViewMode(_ sender: Any?) {
        let mode: ViewMode
        if let number = (sender as? NSMenuItem)?.representedObject as? Int, let value = ViewMode(rawValue: number) {
            mode = value
        } else if let control = sender as? NSSegmentedControl,
                  let value = ViewMode(rawValue: control.selectedSegment) {
            mode = value
        } else {
            mode = viewMode
        }
        guard mode != viewMode else {
            syncModeSelection()
            return
        }
        if mode == .single {
            QuickLookPresenter.shared.closeIfVisible()
        }
        viewMode = mode
        if mode != .single { browseMode = mode }
        syncModeSelection()
        refreshUI(force: true)
        focusContent()
    }

    /// The toolbar's view switcher is the only place the current mode is shown, so every path
    /// that changes the mode goes through here instead of each one poking a control.
    private func syncModeSelection() {
        segmentedControl(.viewMode)?.selectedSegment = viewMode.rawValue
        syncZoomSelection()
        syncGridStyleSelection()
    }

    /// The toolbar shows the wall's density only while the wall is on screen; the segments are
    /// added and removed rather than disabled, so the control never sits there implying a choice
    /// that does not exist in this mode.
    /// 顶栏所有按钮固定原位，切模式只改可用状态（置灰而不隐藏抽走），彻底消除点击时整排按钮左右乱跳。
    func syncZoomSelection() {
        guard let control = segmentedControl(.zoomLevel) else { return }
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
        styleControl.role = .tabs
        styleControl.selectedSegment = gridController.style.rawValue
        styleControl.target = self
        styleControl.action = #selector(styleSegmentPressed(_:))
        return styleControl
    }

    @objc private func styleSegmentPressed(_ sender: Any) {
        let index = (sender as? NSSegmentedControl)?.selectedSegment ?? (sender as? NSMenuItem)?.tag
        guard let index, let style = GridStyle(rawValue: index) else { return }
        gridController.setStyle(style)
        setStatus(style == .square ? "正方形：撑满格子，长边居中裁切" : "适应：完整显示每张照片")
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
        session.load(folder)
        if session.isLoading {
            setStatus("正在打开 \(folder.lastPathComponent)…")
        }
        focusContent()
    }

    @objc func goBack() {
        guard let folder = backHistory.popLast() else { return }
        if let current = session.directory { forwardHistory.append(current) }
        switchMode(browseMode)
        loadFolder(folder)
    }

    @objc func goForward() {
        guard let folder = forwardHistory.popLast() else { return }
        if let current = session.directory { backHistory.append(current) }
        switchMode(browseMode)
        loadFolder(folder)
    }

    private func handleMouseSideNavigation(_ direction: Int) {
        if direction < 0 {
            // 在内建大图中按鼠标「返回」侧键，等价于点左上角「← 返回」退回刚才的缩略图墙/列表；
            // 在缩略图墙或列表中则退回历史记录里的上一个目录。
            if viewMode == .single {
                switchMode(browseMode)
                focusContent()
            } else {
                goBack()
            }
        } else if direction > 0, viewMode != .single {
            goForward()
        }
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
        panel.title = "选择文件夹"
        panel.prompt = "打开"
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
        // 用户明确要求"重新读取"：绕开保鲜期的零 I/O 捷径，至少 stat 一次目录 mtime 再决定要不要重扫。
        // （缩略图缓存不在这里作废——那是"硬刷新"的事。）
        session.refresh(trustingCache: false)
    }

    /// 硬刷新：把**当前目录这棵树**的缩略图缓存删掉，再重新读目录。
    ///
    /// 与"重新读取"（菜单「重新读取文件夹」）的区别：重新读取只重新核实并枚举目录，**缩略图缓存
    /// 照旧命中**，所以原图内容没变时你看到的还是同一批缩略图。硬刷新是"我不信这棵树的缓存了"——
    /// 比如你替换了某个子目录里的照片、或者怀疑缩略图对不上——于是把这棵树下的缓存作废重来。
    ///
    /// 三条边界，都是刻意的：
    /// * **只刷这棵树**：清理范围是"当前目录 + 它下面所有层"，兄弟目录、别处的缓存一动不动。
    /// * **只删缩略图**：原图和排序偏好照旧保留。
    /// * **不是全清**：想清空整个缓存去设置页（⌘,）里点"清空缓存"。
    @objc func hardRefreshFolder() {
        guard let directory = session.directory else { return }
        let stats = ThumbnailCache.shared.cachedSubtree(of: directory)
        let alert = NSAlert()
        alert.messageText = "硬刷新「\(directory.lastPathComponent)」？"
        alert.informativeText = stats.count > 0
            ? "将丢弃这个目录及其子目录下的 \(stats.count) 张缩略图缓存（\(Self.byteText(stats.bytes))），然后重新读取。原图不受影响，其他目录的缓存也不会动。"
            : "这个目录树下还没有缩略图缓存，将直接重新读取。"
        alert.addButton(withTitle: "硬刷新")
        alert.addButton(withTitle: "取消")
        alert.alertStyle = .warning
        guard let window else { return }
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            self.performHardRefresh(directory)
        }
    }

    private func performHardRefresh(_ directory: URL) {
        setStatus("正在清理「\(directory.lastPathComponent)」的缓存…")
        spinner.startAnimation(nil)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let removed = ThumbnailCache.shared.purgeSubtree(of: directory)
            // 清单缓存也要一起作废：硬刷新的意思是"这棵树我不信了"，包括"它里面有什么"。
            let droppedIndexes = DirectoryIndexCache.shared.removeSubtree(of: directory)
            DispatchQueue.main.async {
                guard let self else { return }
                self.spinner.stopAnimation(nil)
                self.setStatus("硬刷新：已丢弃 \(removed.count) 张缩略图（\(Self.byteText(removed.bytes))）"
                    + "和 \(droppedIndexes) 份目录清单，正在重新读取…")
                // 内存里的那两层也要扔掉，否则屏幕上还是旧图、还是旧拼贴——硬刷新就成了假的。
                ThumbnailMemoryStore.shared.removeAll()
                self.gridController.forgetRenderedThumbnails()
                self.session.refresh()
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
        // 菜单项叫「使用引导」就该给引导页：以前它打开的是设置窗口的“关于”分区。
        SettingsWindowController.shared.showOnboarding()
    }

    @objc func goUp() {
        guard let current = session.directory else { return }
        let parent = current.deletingLastPathComponent()
        guard parent.path != current.path, parent.path != "/" || current.path != "/" else { return }
        switchMode(browseMode)
        open(parent)
    }

    @objc func openSelection() {
        guard let item = session.current else { return }
        if item.isDirectory {
            switchMode(browseMode)
            open(item.url)
        } else {
            switchMode(.single)
            focusContent()
        }
    }

    /// 访达式「打开」：文件交给系统默认应用，单个文件夹就在应用里进去。双击和菜单都走这里。
    @objc func openItem() {
        let items = session.selectedItems
        guard !items.isEmpty else { return }
        if items.count == 1, let only = items.first, only.isDirectory {
            switchMode(browseMode)
            open(only.url)
            return
        }
        let urls = items.filter { !$0.isDirectory }.map(\.url)
        guard !urls.isEmpty else { return }
        for url in urls { NSWorkspace.shared.open(url) }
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
        panel.message = "选择用来打开所选项目的应用"
        panel.prompt = "打开"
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
                self?.setStatus("无法用所选应用打开：\(error.localizedDescription)")
            }
        }
    }

    // MARK: - 自己的文件操作（剪切／拷贝／粘贴／删除）

    /// 剪切：进自己的文件剪贴板（同时在系统剪贴板里放一份文件 URL，别的 App 也能粘）。
    @objc func cutSelection() {
        if let editor = window?.firstResponder as? NSTextView { editor.cut(nil); return }
        let urls = session.selectedItems.map(\.url)
        guard !urls.isEmpty else { return }
        FileClipboard.shared.cut(urls)
        setStatus("已剪切 \(urls.count) 项")
    }

    /// 编辑菜单的 ⌘V：文本框里粘文字，否则粘文件。
    @objc func pasteSelection() {
        if let editor = window?.firstResponder as? NSTextView { editor.paste(nil); return }
        paste(move: false)
    }

    /// 空白处右键的「粘贴项目」；按住 ⌥ 时菜单项换成「移动粘贴项目」。
    @objc func pasteItems() { paste(move: false) }
    @objc func movePastedItems() { paste(move: true) }

    private func paste(move: Bool) {
        guard let directory = session.directory, !FileOperations.shared.isRunning else { return }
        let pending = FileClipboard.shared.pending
        let urls = pending.urls.filter {
            $0.deletingLastPathComponent().standardizedFileURL != directory.standardizedFileURL
        }
        guard !urls.isEmpty else { setStatus("没有可粘贴的项目"); return }
        let moving = move || pending.move
        runFileJob(.transfer(destination: directory, move: moving), urls: urls, verb: moving ? "移动" : "拷贝")
        // 剪切粘贴成功后剪贴板就该空了，否则同一批会被粘第二次。
        if moving { FileClipboard.shared.clear() }
    }

    /// 运行一批文件操作，结束后把成功的项从清单里去掉（拷进当前目录则刷新）。
    private func runFileJob(_ job: FileOperations.Job, urls: [URL], verb: String,
                            completion: (() -> Void)? = nil) {
        guard !urls.isEmpty, !FileOperations.shared.isRunning else { completion?(); return }
        let directory = session.directory
        FileOperations.shared.run(job, urls: urls, progress: { [weak self] text in
            self?.setStatus(text)
        }, completion: { [weak self] outcome in
            guard let self else { completion?(); return }
            switch job {
            case .transfer(let destination, let move):
                if destination.standardizedFileURL == directory?.standardizedFileURL {
                    // 刚拷进来的文件要出现在墙上：这里已经知道目录变了，不能吃保鲜期的缓存。
                    self.session.refresh(trustingCache: false)
                } else if move {
                    self.session.forget(outcome.done)
                }
            case .trash, .delete:
                self.session.forget(outcome.done)
            }
            self.setStatus(outcome.summary(verb: verb))
            completion?()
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
                directory, items: session.items, volume: session.volume, browser: self)
        }
    }

    /// 空白处右键「显示简介」：查看当前打开文件夹本身的简介。
    @objc func showCurrentFolderInfo() {
        guard let directory = session.directory else { return }
        FileInfoWindowController.shared.showCurrentDirectory(
            directory, items: session.items, volume: session.volume, browser: self)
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
        let urls = session.selectedItems.map(\.url)
        guard !urls.isEmpty, !FileOperations.shared.isRunning else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var withTrash: [URL] = []
            var withoutTrash: [URL] = []
            var volumeTrashCache: [String: Bool] = [:]
            for url in urls {
                let dirKey = url.deletingLastPathComponent().standardizedFileURL.path
                let hasTrash: Bool
                if let cached = volumeTrashCache[dirKey] {
                    hasTrash = cached
                } else {
                    let found = FileOperations.trashDirectory(for: url) != nil
                    volumeTrashCache[dirKey] = found
                    hasTrash = found
                }
                if hasTrash { withTrash.append(url) } else { withoutTrash.append(url) }
            }
            DispatchQueue.main.async {
                guard let self, !FileOperations.shared.isRunning else { return }
                guard !withTrash.isEmpty else { return self.askToDelete(withoutTrash) }
                self.runFileJob(.trash, urls: withTrash, verb: "移到废纸篓") { [weak self] in
                    self?.askToDelete(withoutTrash)
                }
            }
        }
    }

    /// 立即删除（不进废纸篓），右键里的「立即删除…」和 ⌥Delete 都走这里。
    @objc func deletePermanently() {
        let urls = session.selectedItems.map(\.url)
        guard !urls.isEmpty, !FileOperations.shared.isRunning else { return }
        askToDelete(urls)
    }

    private func askToDelete(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let reason = FileOperations.trashDirectory(for: urls[0]) == nil
            ? "这个卷上没有回收站，删掉就找不回来了。"
            : "立即删除不进废纸篓，删掉就找不回来了。"
        confirmDelete(urls, because: reason)
    }

    private func confirmDelete(_ urls: [URL], because reason: String) {
        guard let window, !urls.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = urls.count == 1
            ? "立即删除「\(urls[0].lastPathComponent)」？"
            : "立即删除这 \(urls.count) 项？"
        alert.informativeText = reason
        alert.alertStyle = .warning
        alert.addButton(withTitle: "立即删除")
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.runFileJob(.delete, urls: urls, verb: "删除")
        }
    }

    @objc func renameSelection() {
        guard let item = session.current, let window else { return }
        let alert = NSAlert()
        alert.messageText = "重命名"
        alert.informativeText = item.name
        alert.addButton(withTitle: "重命名")
        alert.addButton(withTitle: "取消")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = item.name
        alert.accessoryView = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            _ = self?.session.rename(item, to: field.stringValue)
        }
    }

    @objc func newFolder() {
        guard let directory = session.directory, let window else { return }
        let alert = NSAlert()
        alert.messageText = "新建文件夹"
        alert.addButton(withTitle: "创建")
        alert.addButton(withTitle: "取消")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = "未命名文件夹"
        alert.accessoryView = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            _ = directory
            self?.session.createFolder(named: field.stringValue)
        }
    }

    @objc func copyFilePaths() {
        let paths = session.selectedItems.map(\.url.path)
        guard !paths.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(paths.joined(separator: "\n"), forType: .string)
        setStatus("已拷贝 \(paths.count) 条路径")
    }

    /// Entry point used by drag-and-drop and by the sidebar.
    ///
    /// 以前这里只提示「请在访达中管理文件」；现在文件操作已经实现，就真的拷／移进去，
    /// 走 `FileManager`，和访达拖放的结果一致（同名不覆盖，自动加序号）。
    func transferFiles(_ urls: [URL], to destination: URL, move: Bool) {
        guard !urls.isEmpty else { return }
        runFileJob(.transfer(destination: destination, move: move), urls: urls, verb: move ? "移动" : "拷贝")
    }

    @objc func copySelection() {
        if let editor = window?.firstResponder as? NSTextView { editor.copy(nil); return }
        let urls = session.selectedItems.map(\.url)
        guard !urls.isEmpty else { return }
        FileClipboard.shared.copy(urls)
        setStatus("已拷贝 \(urls.count) 项")
    }

    @objc func toggleInspector() {
        gridController.pauseBackgroundWorkForInteractiveResize()
        let opening = !inspectorVisible
        if opening {
            inspector.show(item: session.current)
        }
        inspectorVisible = opening
        (toolbarItem(.photoInfo) as? GlassButtonToolbarItem)?.setActive(inspectorVisible)
    }

    @objc func toggleSidebar() {
        gridController.pauseBackgroundWorkForInteractiveResize()
        sidebarVisible.toggle()
    }

    @objc func toggleFilenames() {
        let next = !gridController.showsFilenames
        gridController.setShowsFilenames(next, persist: true)
    }

    @objc func toggleFilmstrip() {
        viewMode = .single
        syncModeSelection()
        singleController.view.isHidden = false
        singleController.toggleFilmstrip()
        refreshUI(force: true)
    }

    @objc func zoomIn() { zoomWall(by: 1) }
    @objc func zoomOut() { zoomWall(by: -1) }
    @objc func fitToWindow() { zoomWall(by: 0) }

    /// ⌘+ / ⌘- / ⌘0 mean two different things depending on the mode: on the wall they step the
    /// tile size through its fixed range, and in the single-photo view they scale the photo.
    private func zoomWall(by steps: Int) {
        switch viewMode {
        case .grid:
            guard steps != 0 else {
                // ⌘0 restores the default wall, the way it restores the photo's fit.
                gridController.setZoom(.five)
                setStatus("一行 \(gridController.zoomDescription)")
                return
            }
            gridController.stepZoom(steps)
            setStatus("一行 \(gridController.zoomDescription)")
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

    @objc func copyExif() {
        inspector.copyMetadata()
    }

    @objc func reloadExif() {
        inspector.reloadMetadataFromMenu()
        setStatus("正在重新运行 exiftool")
    }

    @objc func focusSearch() {
        window?.makeFirstResponder(searchField)
    }

    @objc func selectAllItems() {
        if let editor = window?.firstResponder as? NSTextView { editor.selectAll(nil); return }
        session.selectAll()
    }

    @objc func sortByName() { applySort(.name) }
    @objc func sortByDate() { applySort(.dateModified) }
    @objc func sortByCreatedDate() { applySort(.dateCreated) }
    @objc func sortBySize() { applySort(.size) }
    @objc func sortByKind() { applySort(.kind) }

    private func applySort(_ key: SortKey) {
        session.toggleSort(key)
        setStatus("排序：\(key.title)\(session.ascending ? " ↑" : " ↓")")
    }

    /// Programmatic switch that also keeps the toolbar's view switcher in sync.
    func switchMode(_ mode: ViewMode) {
        guard mode != viewMode else { return }
        if mode == .single {
            QuickLookPresenter.shared.closeIfVisible()
        }
        if mode != .single { browseMode = mode }
        viewMode = mode
        syncModeSelection()
        singleController.view.isHidden = mode != .single
        refreshUI(force: true)
    }

    func step(_ delta: Int) {
        session.step(delta)
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        // 文件操作跑着的时候，Esc 先当取消用。
        if event.keyCode == 53, FileOperations.shared.isRunning {
            FileOperations.shared.cancel()
            setStatus("正在取消…")
            return true
        }
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        switch event.keyCode {
        case 53 where viewMode == .single: switchMode(browseMode); focusContent(); return true
        case 123 where viewMode == .single: step(-1); return true
        case 124 where viewMode == .single: step(1); return true
        case 115: session.selectFirst(); return true
        case 119: session.selectLast(); return true
        case 36, 76: openSelection(); return true
        case 51, 117: moveToTrash(); return true
        case 49: return quickLookFromKeyboard()
        default: return false
        }
    }

    /// 空格键：按设置页「空格键预览」偏好进入应用内大图画廊（默认，0ms 缩略图垫底）或开关系统原生 Quick Look。
    private func quickLookFromKeyboard() -> Bool {
        guard viewMode == .list || viewMode == .grid else { return false }
        if QuickLookPresenter.shared.isVisible {
            QuickLookPresenter.shared.closeIfVisible()
            return true
        }
        guard !session.selection.isEmpty else { return false }
        switch AppPreferences.spacebarPreviewMode {
        case .gallery:
            if let item = session.current, !item.isDirectory {
                switchMode(.single)
                focusContent()
                return true
            }
            if let payload = quickLookSelectionPayload() {
                QuickLookPresenter.shared.toggle(payload.urls, startingAt: payload.startIndex, browser: self)
            }
            return true
        case .quickLook:
            if let payload = quickLookSelectionPayload() {
                QuickLookPresenter.shared.toggle(payload.urls, startingAt: payload.startIndex, browser: self)
            }
            return true
        }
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
        if lastDisplayedDirectory != session.directory {
            lastDisplayedDirectory = session.directory
            pathControl.showDirectory(session.directory)
            window?.title = session.directory?.lastPathComponent ?? "RawGlance"
            window?.representedURL = session.directory
        }
        // Navigation enablement is AppKit's: `validateToolbarItem` answers for these items.
        window?.toolbar?.validateVisibleItems()
        (toolbarItem(.contentFilter) as? FilterToolbarItem)?.apply(filter: session.filter)
        (toolbarItem(.sortOrder) as? SortToolbarItem)?.apply(sortKey: session.sortKey, ascending: session.ascending)
        (toolbarItem(.photoInfo) as? GlassButtonToolbarItem)?.setActive(inspectorVisible)
        activate(viewMode)
        switch viewMode {
        case .list:
            listController.reload()
            if force { listController.scrollToSelection() }
        case .grid:
            gridController.reload()
            if force { gridController.scrollToSelection() }
        case .single:
            singleController.showSelection()
        }
        // Every mode draws every entry it lists — the wall gives a folder a tile of its own — so
        // the placeholder belongs to a listing that is genuinely empty and nothing else. It used to
        // appear in the wall whenever a folder held nothing but subfolders, which painted
        // 「这里还没有可显示的项目」 on top of the folder tiles that were already on screen.
        updateSelectionLabel()
        emptyState.isHidden = !session.items.isEmpty
        if inspectorVisible { inspector.show(item: session.current) }
        if QuickLookPresenter.shared.isVisible, let payload = quickLookSelectionPayload() {
            QuickLookPresenter.shared.syncIfVisible(payload.urls, startingAt: payload.startIndex, browser: self)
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
        if session.directory != nil {
            if let error = session.loadError {
                emptyTitle.stringValue = "目录不可用"
                emptyDetail.stringValue = error + " · 可用「文件 → 重新读取文件夹」重试，或换个位置"
            } else {
            emptyTitle.stringValue = session.isLoading ? "正在打开文件夹…" : "这里还没有可显示的项目"
            emptyDetail.stringValue = session.searchText.isEmpty ? "可切换文件类型，或选择其他文件夹" : "试试其他关键词，或清空搜索"
            }
        }
        updateStats()
    }

    private func updateStats() {
        let pipeline = viewMode == .grid ? gridController.thumbnails
            : (viewMode == .list ? listController.thumbnails : singleController.thumbnails)
        let read = byteFormatter.string(fromByteCount: Int64(pipeline.bytesTransferred))
        let tip = "缩略图 \(pipeline.decodedCount) 张 · 读取 \(read)"
        statsLabel.toolTip = tip

        let count = session.items.count
        let total = session.totalUnfilteredCount
        let selected = session.selection.count
        let summary: String
        if session.directory == nil || selected == 1 {
            summary = ""
        } else if selected > 1 {
            summary = "已选 \(selected) / \(count) 项"
        } else if total > count {
            summary = "\(count) / \(total) 项"
        } else {
            summary = "\(count) 项"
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
        if selectionLabel.isHidden { selectionLabel.isHidden = false }
    }

    /// Test hook: what the status bar is showing for the current selection.
    var selectionLabelText: String { selectionLabel.stringValue }

    private func setStatus(_ text: String) {
        statusClearToken &+= 1
        let token = statusClearToken

        // 常规枚举完成后的「已读取 · N 个项目」与右侧项目数重复，空闲时收起不常驻占位。
        if !session.isLoading && (text.hasPrefix("已读取") || text.hasPrefix("已刷新")) {
            statusLabel.stringValue = ""
            statusLabel.isHidden = true
            spinner.stopAnimation(nil)
            spinner.isHidden = true
            return
        }

        let isBusy = session.isLoading || text.contains("正在")
        let isError = text.contains("找不到") || text.contains("不是文件夹")
            || text.contains("没有权限") || text.contains("无法") || text.contains("不可用")
            || text.contains("失败")
        statusLabel.textColor = isError ? .systemRed : .secondaryLabelColor
        statusLabel.stringValue = text
        statusLabel.isHidden = text.isEmpty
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
                }
            }
        }
    }

    // MARK: - Toolbar actions

    /// Shared by the toolbar group and the 显示 menu, so both routes agree on one source of
    /// truth instead of each writing its own control's state back into the session.
    @objc func setContentFilter(_ sender: Any?) {
        if let number = (sender as? NSMenuItem)?.representedObject as? Int,
           let filter = ContentFilter(rawValue: number) {
            session.filter = filter
        }
        (toolbarItem(.contentFilter) as? FilterToolbarItem)?.apply(filter: session.filter)
    }

    @objc func setAppearanceMode(_ sender: Any?) {
        guard let raw = (sender as? NSMenuItem)?.representedObject as? String,
              let mode = AppAppearanceMode(rawValue: raw) else { return }
        AppPreferences.appearanceMode = mode
        Task { @MainActor in
            SettingsWindowController.shared.model.refreshPreferences()
        }
    }

    @objc private func searchChanged() {
        session.searchText = searchField.stringValue
    }

    // MARK: - Menu validation

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(toggleInspector):
            menuItem.title = inspectorVisible ? "隐藏元数据面板" : "显示元数据面板"
            menuItem.state = inspectorVisible ? .on : .off
            return true
        case #selector(toggleSidebar):
            menuItem.title = sidebarVisible ? "隐藏侧边栏" : "显示侧边栏"
            menuItem.state = sidebarVisible ? .on : .off
            return true
        case #selector(toggleFilenames):
            menuItem.title = gridController.showsFilenames ? "隐藏文件名" : "显示文件名"
            menuItem.state = gridController.showsFilenames ? .on : .off
            return true
        case #selector(copyExif):
            return session.current != nil
        case #selector(reloadExif):
            return session.current != nil
        case #selector(copySelection):
            return window?.firstResponder is NSTextView || !session.selection.isEmpty
        case #selector(openItem), #selector(showQuickLook), #selector(copyFilePaths),
             #selector(moveToTrash), #selector(deletePermanently), #selector(revealInFinder):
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
            return window?.firstResponder is NSTextView || !session.selection.isEmpty
        case #selector(pasteSelection), #selector(pasteItems), #selector(movePastedItems):
            return window?.firstResponder is NSTextView
                || (session.directory != nil && !FileClipboard.shared.isEmpty)
        case #selector(goBack): return !backHistory.isEmpty
        case #selector(goForward): return !forwardHistory.isEmpty
        case #selector(goUp):
            guard let directory = session.directory else { return false }
            return directory.path != "/"
        case #selector(openFolder), #selector(newFolder), #selector(focusSearch), #selector(reloadFolder),
             #selector(showMainWindowAction):
            return true
        case #selector(setViewMode):
            if let raw = menuItem.representedObject as? Int {
                menuItem.state = raw == viewMode.rawValue ? .on : .off
            }
            return true
        case #selector(setAppearanceMode):
            if let raw = menuItem.representedObject as? String {
                menuItem.state = raw == AppPreferences.appearanceMode.rawValue ? .on : .off
            }
            return true
        case #selector(setContentFilter):
            if let raw = menuItem.representedObject as? Int {
                menuItem.state = raw == session.filter.rawValue ? .on : .off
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
        case #selector(toggleFilmstrip):
            menuItem.state = viewMode == .single ? .on : .off
            return true
        case #selector(zoomIn), #selector(zoomOut), #selector(fitToWindow):
            // The waterfall zooms its own tiles, so these stay meaningful outside the
            // single-photo view instead of switching modes behind the user's back.
            return viewMode.isWall || viewMode == .single
        case #selector(previousPhoto):
            return !session.items.isEmpty && (session.selection.first ?? 0) > 0
        case #selector(nextPhoto):
            return !session.items.isEmpty && (session.selection.first ?? -1) < session.items.count - 1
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
    var filmstripVisible: Bool { !filmstrip.isHidden }

    func select(_ requestedIndex: Int) {
        session.select(index: requestedIndex)
    }
}

// MARK: - Toolbar items

extension NSToolbarItem.Identifier {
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
    static let openFolder = NSToolbarItem.Identifier("PhotoBrowser.openFolder")
}

/// The toolbar is built entirely from system items and system controls, so macOS 27 supplies the
/// glass grouping, the overflow menu and the light/dark rendering. `.sidebarTrackingSeparator`
/// makes the leading section track the real sidebar, which only works because the content view
/// controller is now an `NSSplitViewController`.
extension BrowserController: NSToolbarDelegate {
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [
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
        case .navigationBack:
            let item = glassButton(.navigationBack, symbol: "chevron.left", label: "返回",
                                   toolTip: "返回", action: #selector(goBack)) { [weak self] in
                !(self?.backHistory.isEmpty ?? true)
            }
            item.isNavigational = true
            return item
        case .navigationForward:
            let item = glassButton(.navigationForward, symbol: "chevron.right", label: "前进",
                                   toolTip: "前进", action: #selector(goForward)) { [weak self] in
                !(self?.forwardHistory.isEmpty ?? true)
            }
            item.isNavigational = true
            return item
        case .viewMode:
            let actions = ViewMode.allCases.map { mode in
                let item = NSMenuItem(title: mode.title, action: #selector(setViewMode(_:)), keyEquivalent: "")
                item.representedObject = mode.rawValue
                return item
            }
            return glassItem(.viewMode, label: "视图", control: makeModeControl(), actions: actions)
        case .zoomLevel:
            let control = NSSegmentedControl()
            control.segmentCount = 2
            control.segmentStyle = .separated
            control.trackingMode = .momentary
            // −/+ 是**照片大小**：− 让照片变小、一行更多张，和苹果相册一致（`GridZoom` 的顺序是
            // 9/7/5/3，`stepZoom(-1)` 走向 9）。以前这里写的是「每行少一张」，方向和实际效果正相反。
            control.setImage(toolbarSymbol("minus.magnifyingglass", label: "缩小缩略图，一行更多张"), forSegment: 0)
            control.setToolTip("缩小缩略图（一行更多张）", forSegment: 0)
            control.setImage(toolbarSymbol("plus.magnifyingglass", label: "放大缩略图，一行更少张"), forSegment: 1)
            control.setToolTip("放大缩略图（一行更少张）", forSegment: 1)
            control.target = self
            control.action = #selector(zoomSegmentPressed(_:))
            let item = glassItem(.zoomLevel, label: "缩略图大小", control: control,
                                 showsInnerTrack: true, actions: [
                NSMenuItem(title: "缩小缩略图", action: #selector(zoomOut), keyEquivalent: ""),
                NSMenuItem(title: "放大缩略图", action: #selector(zoomIn), keyEquivalent: "")
            ])
            item.toolTip = "调整大小"
            syncZoomSelection()
            return item
        case .gridStyle:
            let actions = GridStyle.allCases.map { style in
                let item = NSMenuItem(title: style.title, action: #selector(styleSegmentPressed(_:)), keyEquivalent: "")
                item.tag = style.rawValue
                return item
            }
            let item = glassItem(.gridStyle, label: "排列", control: makeStyleControl(), actions: actions)
            item.toolTip = "适应 / 正方形"
            syncGridStyleSelection()
            return item
        case .contentFilter:
            return makeFilterItem()
        case .sortOrder:
            return makeSortItem()
        case .photoSearch:
            return makeFixedSearchItem()
        case .photoInfo:
            let item = glassButton(.photoInfo, symbol: "sidebar.right", label: "信息",
                                   toolTip: "照片信息", action: #selector(toggleInspector))
            item.setActive(inspectorVisible)
            return item
        case .openFolder:
            return glassButton(.openFolder, symbol: "folder.badge.plus", label: "打开",
                               toolTip: "打开文件夹", action: #selector(openFolder))
        default:
            return nil
        }
    }

    private func glassButton(_ identifier: NSToolbarItem.Identifier, symbol: String, label: String,
                             toolTip: String, action: Selector,
                             isEnabledProvider: (() -> Bool)? = nil) -> GlassButtonToolbarItem {
        let item = GlassButtonToolbarItem(
            identifier,
            image: toolbarSymbol(symbol, label: label),
            label: label,
            toolTip: toolTip,
            target: self,
            action: action,
            isEnabledProvider: isEnabledProvider
        )
        return item
    }

    private func toolbarSymbol(_ symbol: String, label: String) -> NSImage? {
        NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: 15.5, weight: .medium))
    }

    private func glassItem(_ identifier: NSToolbarItem.Identifier, label: String,
                           control: NSSegmentedControl,
                           showsInnerTrack: Bool = false,
                           actions: [NSMenuItem]) -> NSToolbarItem {
        let item = GlassToolbarItem(identifier, control: control, showsInnerTrack: showsInnerTrack)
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

    /// 固定宽度的紧凑筛选下拉胶囊：默认显示「筛选」，选中具体类型时高亮显示如「RAW」，宽度恒定不推挤相邻按钮。
    private func makeFilterItem() -> FilterToolbarItem {
        let item = FilterToolbarItem(.contentFilter) { [weak self] filter in
            guard let self else { return }
            self.session.filter = filter
            (self.toolbarItem(.contentFilter) as? FilterToolbarItem)?.apply(filter: filter)
        }
        item.apply(filter: session.filter)
        return item
    }

    /// 固定宽度的液态玻璃搜索框工具栏项：不再使用会自动折叠成圆图标的 `NSSearchToolbarItem`，彻底杜绝工具栏伸缩跳动。
    private func makeFixedSearchItem() -> NSToolbarItem {
        configureSearchField()
        return GlassSearchToolbarItem(.photoSearch, searchField: searchField)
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
        modeControl.segmentCount = ViewMode.allCases.count
        for (index, mode) in ViewMode.allCases.enumerated() {
            modeControl.setImage(toolbarSymbol(mode.symbol, label: mode.title), forSegment: index)
            modeControl.setToolTip(mode == .single ? "大图与胶片带（空格）" : mode.title, forSegment: index)
        }
        modeControl.trackingMode = .selectOne
        modeControl.segmentStyle = .automatic
        modeControl.role = .tabs
        modeControl.selectedSegment = viewMode.rawValue
        modeControl.target = self
        modeControl.action = #selector(setViewMode(_:))
        return modeControl
    }
}

/// 统一的内层液态玻璃高光胶囊轨道：
/// 让非 `.tabs` 类工具栏项（返回/前进、缩放、排序、筛选、搜索、信息栏开关）在深浅色模式下都具备与视图切换器一致的双层玻璃折射边缘与激活液滴质感。
final class GlassInnerTrackView: NSView {
    var onAppearanceChange: ((Bool) -> Void)?
    var isHighlightedGlass = false {
        didSet {
            if isHighlightedGlass != oldValue { refreshColors() }
        }
    }
    var showsCenterDivider = false {
        didSet { dividerLayer.isHidden = !showsCenterDivider }
    }

    var isDarkAppearance: Bool {
        effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    private let dividerLayer = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        dividerLayer.isHidden = true
        layer?.addSublayer(dividerLayer)
        refreshColors()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height * 0.5
        let divH = max(12, bounds.height - 12)
        dividerLayer.frame = CGRect(x: floor(bounds.midX), y: floor((bounds.height - divH) * 0.5),
                                    width: 1, height: divH)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshColors()
        onAppearanceChange?(isDarkAppearance)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors()
        onAppearanceChange?(isDarkAppearance)
    }

    private func refreshColors() {
        let isDark = isDarkAppearance
        let fill: NSColor
        let border: NSColor
        let divider: NSColor
        if isDark {
            fill = isHighlightedGlass
                ? NSColor(calibratedWhite: 1.0, alpha: 0.20)
                : NSColor(calibratedWhite: 1.0, alpha: 0.085)
            border = isHighlightedGlass
                ? NSColor(calibratedWhite: 1.0, alpha: 0.36)
                : NSColor(calibratedWhite: 1.0, alpha: 0.18)
            divider = NSColor(calibratedWhite: 1.0, alpha: 0.16)
        } else {
            fill = isHighlightedGlass
                ? NSColor(calibratedWhite: 1.0, alpha: 0.86)
                : NSColor(calibratedWhite: 1.0, alpha: 0.52)
            border = isHighlightedGlass
                ? NSColor(calibratedWhite: 1.0, alpha: 0.96)
                : NSColor(calibratedWhite: 0.0, alpha: 0.09)
            divider = NSColor(calibratedWhite: 0.0, alpha: 0.11)
        }
        layer?.backgroundColor = fill.cgColor
        layer?.borderColor = border.cgColor
        layer?.borderWidth = 0.75
        dividerLayer.backgroundColor = divider.cgColor
    }
}

final class GlassButtonToolbarItem: NSToolbarItem {
    let glass = NSGlassEffectView()
    private let innerTrack = GlassInnerTrackView()
    private let button = NSButton()
    private let isEnabledProvider: (() -> Bool)?

    private static let capsuleHeight: CGFloat = 36
    private static let capsuleWidth: CGFloat = 42

    init(_ identifier: NSToolbarItem.Identifier,
         image: NSImage?,
         label: String,
         toolTip: String,
         target: AnyObject,
         action: Selector,
         isEnabledProvider: (() -> Bool)? = nil) {
        self.isEnabledProvider = isEnabledProvider
        super.init(itemIdentifier: identifier)

        innerTrack.translatesAutoresizingMaskIntoConstraints = false
        button.title = ""
        button.image = image
        button.imagePosition = .imageOnly
        button.isBordered = false
        button.target = target
        button.action = action
        button.toolTip = toolTip
        button.setAccessibilityLabel(label)
        button.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(innerTrack)
        content.addSubview(button)
        NSLayoutConstraint.activate([
            content.widthAnchor.constraint(equalToConstant: Self.capsuleWidth),
            content.heightAnchor.constraint(equalToConstant: Self.capsuleHeight),
            innerTrack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 4),
            innerTrack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -4),
            innerTrack.topAnchor.constraint(equalTo: content.topAnchor, constant: 4),
            innerTrack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -4),
            button.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            button.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            button.topAnchor.constraint(equalTo: content.topAnchor),
            button.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])

        glass.cornerRadius = Self.capsuleHeight / 2
        glass.effectIsInteractive = true
        glass.contentView = content

        let holder = NSStackView(views: [glass])
        holder.edgeInsets = NSEdgeInsets(top: 0, left: 3, bottom: 0, right: 3)
        view = holder
        isBordered = false
        self.label = label
        self.paletteLabel = label
        self.toolTip = toolTip

        let overflow = NSMenuItem(title: label, action: action, keyEquivalent: "")
        overflow.target = target
        menuFormRepresentation = overflow
    }

    func setActive(_ active: Bool) {
        innerTrack.isHighlightedGlass = active
        button.contentTintColor = active ? .controlAccentColor : .labelColor
    }

    override func validate() {
        guard let isEnabledProvider else { return }
        let allowed = isEnabledProvider()
        isEnabled = allowed
        button.isEnabled = allowed
        innerTrack.alphaValue = allowed ? 1.0 : 0.45
    }
}

final class GlassSearchToolbarItem: NSToolbarItem {
    let glass = NSGlassEffectView()
    private let innerTrack = GlassInnerTrackView()

    private static let capsuleHeight: CGFloat = 36
    private static let capsuleWidth: CGFloat = 192

    init(_ identifier: NSToolbarItem.Identifier, searchField: NSSearchField) {
        super.init(itemIdentifier: identifier)

        innerTrack.translatesAutoresizingMaskIntoConstraints = false
        searchField.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(innerTrack)
        content.addSubview(searchField)
        NSLayoutConstraint.activate([
            content.widthAnchor.constraint(equalToConstant: Self.capsuleWidth),
            content.heightAnchor.constraint(equalToConstant: Self.capsuleHeight),
            innerTrack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 4),
            innerTrack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -4),
            innerTrack.topAnchor.constraint(equalTo: content.topAnchor, constant: 4),
            innerTrack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -4),
            searchField.leadingAnchor.constraint(equalTo: innerTrack.leadingAnchor, constant: 8),
            searchField.trailingAnchor.constraint(equalTo: innerTrack.trailingAnchor, constant: -6),
            searchField.centerYAnchor.constraint(equalTo: content.centerYAnchor)
        ])

        glass.cornerRadius = Self.capsuleHeight / 2
        glass.effectIsInteractive = true
        glass.contentView = content

        let holder = NSStackView(views: [glass])
        holder.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 4)
        view = holder
        isBordered = false
        label = "搜索"
        paletteLabel = "搜索"
    }
}

final class FilterToolbarItem: NSToolbarItem {
    let glass = NSGlassEffectView()
    private let innerTrack = GlassInnerTrackView()
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "筛选")
    private let chevronView = NSImageView()
    private let trigger = NSButton()
    private let onSelect: (ContentFilter) -> Void
    private(set) var currentFilter: ContentFilter = .all

    private static let capsuleHeight: CGFloat = 36
    private static let capsuleWidth: CGFloat = 90

    init(_ identifier: NSToolbarItem.Identifier, onSelect: @escaping (ContentFilter) -> Void) {
        self.onSelect = onSelect
        super.init(itemIdentifier: identifier)

        innerTrack.translatesAutoresizingMaskIntoConstraints = false
        iconView.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.alignment = .center
        titleLabel.lineBreakMode = .byClipping
        chevronView.translatesAutoresizingMaskIntoConstraints = false
        chevronView.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .bold))

        trigger.title = ""
        trigger.isBordered = false
        trigger.isTransparent = true
        trigger.target = self
        trigger.action = #selector(openFilterMenu)
        trigger.toolTip = "按文件类型筛选"
        trigger.setAccessibilityLabel("类型筛选")
        trigger.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        for sub in [innerTrack, iconView, titleLabel, chevronView, trigger] { content.addSubview(sub) }
        NSLayoutConstraint.activate([
            content.widthAnchor.constraint(equalToConstant: Self.capsuleWidth),
            content.heightAnchor.constraint(equalToConstant: Self.capsuleHeight),
            innerTrack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 4),
            innerTrack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -4),
            innerTrack.topAnchor.constraint(equalTo: content.topAnchor, constant: 4),
            innerTrack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -4),
            iconView.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 13),
            iconView.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 15),
            iconView.heightAnchor.constraint(equalToConstant: 15),
            chevronView.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            chevronView.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            chevronView.widthAnchor.constraint(equalToConstant: 10),
            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 3),
            titleLabel.trailingAnchor.constraint(equalTo: chevronView.leadingAnchor, constant: -2),
            titleLabel.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            trigger.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            trigger.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            trigger.topAnchor.constraint(equalTo: content.topAnchor),
            trigger.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])

        glass.cornerRadius = Self.capsuleHeight / 2
        glass.effectIsInteractive = true
        glass.contentView = content

        let holder = NSStackView(views: [glass])
        holder.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 4)
        view = holder
        isBordered = false
        label = "筛选"
        paletteLabel = "筛选"
        innerTrack.onAppearanceChange = { [weak self] _ in
            guard let self else { return }
            self.refreshFilterAppearance()
        }
        apply(filter: .all)
    }

    func apply(filter: ContentFilter) {
        currentFilter = filter
        refreshFilterAppearance()
        rebuildOverflowMenu()
    }

    private func refreshFilterAppearance() {
        let active = currentFilter != .all
        innerTrack.isHighlightedGlass = active
        let isDark = innerTrack.isDarkAppearance
        let primary = isDark ? NSColor(calibratedWhite: 1.0, alpha: 0.92) : NSColor(calibratedWhite: 0.0, alpha: 0.86)
        let secondary = isDark ? NSColor(calibratedWhite: 1.0, alpha: 0.65) : NSColor(calibratedWhite: 0.0, alpha: 0.55)
        let tint: NSColor = active ? .controlAccentColor : primary
        let symbol = active ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease"
        iconView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "筛选")?
            .withSymbolConfiguration(.init(pointSize: 13.5, weight: .medium))
        iconView.contentTintColor = tint
        let text = active ? currentFilter.title : "筛选"
        let font = NSFont.systemFont(ofSize: 12, weight: active ? .semibold : .medium)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byClipping
        titleLabel.attributedStringValue = NSAttributedString(string: text, attributes: [
            .font: font,
            .foregroundColor: tint,
            .paragraphStyle: paragraph
        ])
        chevronView.contentTintColor = active ? .controlAccentColor : secondary
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu(title: "筛选")
        for candidate in ContentFilter.allCases {
            if candidate == .images { menu.addItem(.separator()) }
            let item = NSMenuItem(title: candidate.title, action: #selector(menuPicked(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = candidate.rawValue
            item.state = (candidate == currentFilter) ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    private func rebuildOverflowMenu() {
        let overflow = NSMenuItem(title: "筛选", action: nil, keyEquivalent: "")
        overflow.submenu = buildMenu()
        menuFormRepresentation = overflow
    }

    @objc private func openFilterMenu() {
        let menu = buildMenu()
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: glass)
    }

    @objc private func menuPicked(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? Int,
              let picked = ContentFilter(rawValue: raw) else { return }
        onSelect(picked)
    }
}

final class SortToolbarItem: NSToolbarItem {
    let glass = NSGlassEffectView()
    private let innerTrack = GlassInnerTrackView()
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "名称 ↑")
    private let chevronView = NSImageView()
    private let trigger = NSButton()
    private let onSelectKey: (SortKey) -> Void
    private let onSelectDirection: (Bool) -> Void
    private(set) var currentKey: SortKey = .name
    private(set) var currentAscending: Bool = true

    private static let capsuleHeight: CGFloat = 36
    private static let capsuleWidth: CGFloat = 96

    init(_ identifier: NSToolbarItem.Identifier,
         onSelectKey: @escaping (SortKey) -> Void,
         onSelectDirection: @escaping (Bool) -> Void) {
        self.onSelectKey = onSelectKey
        self.onSelectDirection = onSelectDirection
        super.init(itemIdentifier: identifier)

        innerTrack.translatesAutoresizingMaskIntoConstraints = false
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.image = NSImage(systemSymbolName: "arrow.up.arrow.down", accessibilityDescription: "排序")?
            .withSymbolConfiguration(.init(pointSize: 12.5, weight: .medium))
        iconView.contentTintColor = .labelColor

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.alignment = .center
        titleLabel.font = .systemFont(ofSize: 12, weight: .medium)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byClipping

        chevronView.translatesAutoresizingMaskIntoConstraints = false
        chevronView.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .bold))
        chevronView.contentTintColor = .secondaryLabelColor

        trigger.title = ""
        trigger.isBordered = false
        trigger.isTransparent = true
        trigger.target = self
        trigger.action = #selector(openSortMenu)
        trigger.toolTip = "排序方式"
        trigger.setAccessibilityLabel("排序方式")
        trigger.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        for sub in [innerTrack, iconView, titleLabel, chevronView, trigger] { content.addSubview(sub) }
        NSLayoutConstraint.activate([
            content.widthAnchor.constraint(equalToConstant: Self.capsuleWidth),
            content.heightAnchor.constraint(equalToConstant: Self.capsuleHeight),
            innerTrack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 4),
            innerTrack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -4),
            innerTrack.topAnchor.constraint(equalTo: content.topAnchor, constant: 4),
            innerTrack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -4),
            iconView.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            iconView.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 14),
            iconView.heightAnchor.constraint(equalToConstant: 14),
            chevronView.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -11),
            chevronView.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            chevronView.widthAnchor.constraint(equalToConstant: 10),
            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 2),
            titleLabel.trailingAnchor.constraint(equalTo: chevronView.leadingAnchor, constant: -2),
            titleLabel.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            trigger.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            trigger.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            trigger.topAnchor.constraint(equalTo: content.topAnchor),
            trigger.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])

        glass.cornerRadius = Self.capsuleHeight / 2
        glass.effectIsInteractive = true
        glass.contentView = content

        let holder = NSStackView(views: [glass])
        holder.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 4)
        view = holder
        isBordered = false
        label = "排序"
        paletteLabel = "排序"
        innerTrack.onAppearanceChange = { [weak self] _ in
            self?.refreshSortAppearance()
        }
        apply(sortKey: .name, ascending: true)
    }

    func apply(sortKey: SortKey, ascending: Bool) {
        currentKey = sortKey
        currentAscending = ascending
        refreshSortAppearance()
        rebuildOverflowMenu()
    }

    private func refreshSortAppearance() {
        let isDark = innerTrack.isDarkAppearance
        let primary = isDark ? NSColor(calibratedWhite: 1.0, alpha: 0.92) : NSColor(calibratedWhite: 0.0, alpha: 0.86)
        let secondary = isDark ? NSColor(calibratedWhite: 1.0, alpha: 0.65) : NSColor(calibratedWhite: 0.0, alpha: 0.55)
        iconView.contentTintColor = primary
        chevronView.contentTintColor = secondary
        let text = "\(currentKey.shortTitle)\(currentAscending ? " ↑" : " ↓")"
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byClipping
        titleLabel.attributedStringValue = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: primary,
            .paragraphStyle: paragraph
        ])
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu(title: "排序")
        for key in SortKey.allCases {
            let item = NSMenuItem(title: key.title, action: #selector(keyPicked(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = key.rawValue
            item.state = (key == currentKey) ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let asc = NSMenuItem(title: "递增（升序）", action: #selector(directionPicked(_:)), keyEquivalent: "")
        asc.target = self
        asc.tag = 1
        asc.state = currentAscending ? .on : .off
        menu.addItem(asc)
        let desc = NSMenuItem(title: "递减（降序）", action: #selector(directionPicked(_:)), keyEquivalent: "")
        desc.target = self
        desc.tag = 0
        desc.state = !currentAscending ? .on : .off
        menu.addItem(desc)
        return menu
    }

    private func rebuildOverflowMenu() {
        let overflow = NSMenuItem(title: "排序", action: nil, keyEquivalent: "")
        overflow.submenu = buildMenu()
        menuFormRepresentation = overflow
    }

    @objc private func openSortMenu() {
        let menu = buildMenu()
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: glass)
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

final class GlassToolbarItem: NSToolbarItem {
    let control: NSSegmentedControl
    let glass = NSGlassEffectView()
    private let innerTrack = GlassInnerTrackView()

    private static let capsuleHeight: CGFloat = 36
    private static let segmentWidth: CGFloat = 34

    init(_ identifier: NSToolbarItem.Identifier, control: NSSegmentedControl, showsInnerTrack: Bool = false) {
        self.control = control
        super.init(itemIdentifier: identifier)

        control.controlSize = .large
        for index in 0..<control.segmentCount { control.setWidth(Self.segmentWidth, forSegment: index) }
        let content = NSView()
        if showsInnerTrack {
            innerTrack.showsCenterDivider = control.segmentCount == 2
            innerTrack.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(innerTrack)
            NSLayoutConstraint.activate([
                innerTrack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 4),
                innerTrack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -4),
                innerTrack.topAnchor.constraint(equalTo: content.topAnchor, constant: 4),
                innerTrack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -4)
            ])
        }
        control.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(control)
        NSLayoutConstraint.activate([
            content.heightAnchor.constraint(equalToConstant: Self.capsuleHeight),
            control.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            control.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 4),
            control.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -4)
        ])
        glass.cornerRadius = Self.capsuleHeight / 2
        glass.effectIsInteractive = true
        glass.contentView = content

        // 自带材质的工具栏项也需要间距，否则相邻的两组玻璃会融合。
        let holder = NSStackView(views: [glass])
        holder.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 4)
        view = holder
        isBordered = false
    }
}

/// Navigation enablement follows the history the app actually holds, so AppKit asks rather than
/// the app pushing `isEnabled` values at items it may not even have built yet.
extension BrowserController: NSToolbarItemValidation {
    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        switch item.itemIdentifier {
        case .navigationBack:
            return !backHistory.isEmpty
        case .navigationForward:
            return !forwardHistory.isEmpty
        default:
            return true
        }
    }
}
