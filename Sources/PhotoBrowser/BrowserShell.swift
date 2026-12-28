import AppKit
import PhotoBrowserCore

extension NSAlert {
    /// 高影响操作只有明确点选第二个按钮才执行。AppKit 设置默认按钮时会清掉
    /// 它原来的 Esc 等效键，因此只在当前确认框显示期间接管该窗口的 Esc。
    func beginConfirmation(for parent: NSWindow, action: String, destructive: Bool = false,
                           completion: @escaping (Bool) -> Void) {
        let cancel = addButton(withTitle: L("取消"))
        let proceed = addButton(withTitle: action)
        proceed.hasDestructiveAction = destructive
        proceed.keyEquivalent = ""
        let sheet = window
        sheet.defaultButtonCell = cancel.cell as? NSButtonCell
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak parent, weak sheet] event in
            guard event.keyCode == 53, let parent, let sheet, event.window === sheet,
                  parent.attachedSheet === sheet else { return event }
            parent.endSheet(sheet, returnCode: .alertFirstButtonReturn)
            return nil
        }
        beginSheetModal(for: parent) { response in
            if let monitor { NSEvent.removeMonitor(monitor) }
            completion(response == .alertSecondButtonReturn)
        }
    }
}

/// Wraps an existing view so it can be an item in an `NSSplitViewController`.
///
/// The app already owns its panes as plain views; this adapter lets AppKit's split controller
/// manage them without rewriting each one into a view controller.
final class ViewHostingController: NSViewController {
    private let hosted: NSView

    init(_ hosted: NSView) {
        self.hosted = hosted
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = hosted
    }
}

/// The window's container.
///
/// Sidebar, content column and inspector are real split items, so AppKit owns the divider
/// behaviour, the collapse animation, the sidebar's material and its full-screen appearance.
/// The previous shell positioned three views by hand inside the window, which meant none of
/// that was available and the "sidebar" was only a view that happened to sit on the left.
final class BrowserSplitViewController: NSSplitViewController {
    let sidebarItem: NSSplitViewItem
    let contentItem: NSSplitViewItem
    let inspectorItem: NSSplitViewItem
    private weak var inspectorView: InspectorView?
    private var inspectorAnimationGeneration = 0

    init(sidebar: NSView, content: NSView, inspector: NSView) {
        self.inspectorView = inspector as? InspectorView
        sidebarItem = NSSplitViewItem(sidebarWithViewController: ViewHostingController(sidebar))
        contentItem = NSSplitViewItem(viewController: ViewHostingController(content))
        inspectorItem = NSSplitViewItem(inspectorWithViewController: ViewHostingController(inspector))
        super.init(nibName: nil, bundle: nil)

        sidebarItem.canCollapse = true
        sidebarItem.minimumThickness = 180
        sidebarItem.maximumThickness = 340

        contentItem.minimumThickness = 320

        inspectorItem.canCollapse = true
        // 在布局求解时就给足文字宽度，避免先展开到 240，再在完成回调里跳到 322。
        inspectorItem.minimumThickness = InspectorView.preferredWidth
        inspectorItem.maximumThickness = 420
        inspectorItem.isCollapsed = true

        addSplitViewItem(sidebarItem)
        addSplitViewItem(contentItem)
        addSplitViewItem(inspectorItem)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var isSidebarCollapsed: Bool {
        get { sidebarItem.isCollapsed }
        set { setCollapsed(newValue, for: sidebarItem) }
    }

    var isInspectorCollapsed: Bool {
        get { inspectorItem.isCollapsed }
        set { setCollapsed(newValue, for: inspectorItem) }
    }

    /// 遵循 macOS 系统「辅助功能 → 显示 → 减少动态效果」：开启时直接切换不播推拉动画；
    /// 未开启时保持原生分栏滑入滑出推拉动画（配合零约束网格单元冲刺 160Hz 高刷满帧）。
    private func setCollapsed(_ collapsed: Bool, for item: NSSplitViewItem) {
        guard item.isCollapsed != collapsed else { return }
        let isInspector = (item === inspectorItem)
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            if isInspector {
                inspectorAnimationGeneration += 1
                inspectorView?.setSlideAnimating(false, collapsing: false)
            }
            item.isCollapsed = collapsed
            return
        }
        var generation = 0
        if isInspector {
            inspectorAnimationGeneration += 1
            generation = inspectorAnimationGeneration
            inspectorView?.setSlideAnimating(true, collapsing: collapsed, duration: 0.25)
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.22
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            item.animator().isCollapsed = collapsed
        }, completionHandler: { [weak self] in
            guard isInspector, let self, self.inspectorAnimationGeneration == generation else { return }
            self.inspectorView?.setSlideAnimating(false, collapsing: false)
        })
    }
}

/// A native toolbar breadcrumb with an inline field editor for the full filesystem path.
///
/// Breadcrumb items are built strictly from string path segments without assigning `NSPathControl.url`,
/// preventing AppKit from synchronously probing SMB volume icons and localized names on the main thread.
final class FolderAddressBar: NSPathControl, NSTextFieldDelegate {
    private let editor = NSTextField()
    private var currentDirectory: URL?
    private var componentURLs: [URL] = []
    var onNavigate: ((URL) -> Void)?
    var onSubmit: ((String) -> Void)?
    var onCancel: (() -> Void)?
    var onCopy: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        pathStyle = .standard
        controlSize = .small
        font = .systemFont(ofSize: 11.5)
        backgroundColor = .clear
        isEditable = false
        focusRingType = .none
        placeholderString = L("文件夹路径")
        toolTip = L("点上级目录跳转，点当前目录或空白处输入路径，右键复制")
        target = self
        action = #selector(activatePathItem)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.init(1), for: .horizontal)
        widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true

        editor.isBordered = false
        editor.drawsBackground = false
        editor.focusRingType = .none
        editor.cell?.usesSingleLineMode = true
        editor.cell?.isScrollable = true
        editor.font = .systemFont(ofSize: 11.5)
        editor.placeholderString = L("输入文件夹路径")
        editor.setAccessibilityLabel(L("文件夹路径"))
        editor.delegate = self
        editor.isHidden = true
        editor.translatesAutoresizingMaskIntoConstraints = false
        editor.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(editor, positioned: .above, relativeTo: nil)
        NSLayoutConstraint.activate([
            editor.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            editor.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            editor.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func showDirectory(_ directory: URL?) {
        finishEditing()
        currentDirectory = directory?.standardizedFileURL
        guard let directory = currentDirectory else {
            componentURLs = []
            pathItems = []
            return
        }
        var urls: [URL] = []
        var crumbs: [NSPathControlItem] = []
        let parts = directory.pathComponents
        if parts == ["/"] {
            let rootItem = NSPathControlItem()
            rootItem.title = "/"
            rootItem.image = nil
            urls.append(URL(fileURLWithPath: "/", isDirectory: true))
            crumbs.append(rootItem)
        } else {
            var running = URL(fileURLWithPath: "/", isDirectory: true)
            for part in parts where part != "/" {
                running.appendPathComponent(part, isDirectory: true)
                let item = NSPathControlItem()
                item.title = part
                item.image = nil
                urls.append(running)
                crumbs.append(item)
            }
        }
        componentURLs = urls
        pathItems = crumbs
    }

    override func draw(_ dirtyRect: NSRect) {
        if editor.isHidden { super.draw(dirtyRect) }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        guard editor.isHidden else { return }
        let point = convert(event.locationInWindow, from: nil)
        let pathCell = cell as? NSPathCell
        let clicked = pathCell?.pathComponentCell(at: point, withFrame: bounds, in: self)
        if clicked == nil || clicked === pathCell?.pathComponentCells.last {
            beginEditing()
        } else {
            super.mouseDown(with: event)
        }
    }

    @objc private func activatePathItem() {
        let index: Int?
        if let pathCell = cell as? NSPathCell,
           let clickedCell = pathCell.clickedPathComponentCell {
            index = pathCell.pathComponentCells.firstIndex(where: { $0 === clickedCell })
        } else if let clicked = clickedPathItem {
            index = pathItems.firstIndex(where: { $0 === clicked })
        } else {
            index = nil
        }
        guard let index, index < componentURLs.count - 1 else {
            beginEditing()
            return
        }
        onNavigate?(componentURLs[index])
    }

    @objc func beginEditing() {
        guard editor.isHidden, window != nil else { return }
        editor.stringValue = currentDirectory?.path ?? ""
        showError(nil)
        editor.isHidden = false
        needsDisplay = true
        editor.selectText(nil)
    }

    func finishEditing() {
        guard !editor.isHidden else { return }
        editor.isHidden = true
        editor.abortEditing()
        needsDisplay = true
        onCancel?()
    }

    func showError(_ message: String?) {
        let color: NSColor = message == nil ? .labelColor : .systemRed
        editor.textColor = color
        (editor.currentEditor() as? NSTextView)?.textColor = color
        editor.toolTip = message
    }

    func controlTextDidEndEditing(_ notification: Notification) { finishEditing() }

    func controlTextDidChange(_ notification: Notification) {
        showError(nil)
        onCancel?()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            onSubmit?(textView.string)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            finishEditing()
            return true
        default:
            return false
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard editor.isHidden else { return super.menu(for: event) }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(withTitle: L("编辑路径"), action: #selector(beginEditing), keyEquivalent: "").target = self
        let copy = menu.addItem(withTitle: L("复制当前路径"), action: #selector(copyCurrentPath), keyEquivalent: "")
        copy.target = self
        copy.isEnabled = currentDirectory != nil
        return menu
    }

    @objc func copyCurrentPath() {
        guard let currentDirectory else { return }
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(currentDirectory.path, forType: .string) { onCopy?() }
    }

    static func destination(for text: String, relativeTo directory: URL?) -> URL? {
        let input = text.trimmingCharacters(in: .newlines)
        guard !input.trimmingCharacters(in: .whitespaces).isEmpty, !input.contains("\0") else { return nil }
        if input.lowercased().hasPrefix("file:") {
            guard let url = URL(string: input), url.isFileURL,
                  url.host == nil || url.host == "" || url.host?.lowercased() == "localhost",
                  url.query == nil, url.fragment == nil,
                  url.path.hasPrefix("/"), !url.path.contains("\0") else { return nil }
            return url.standardizedFileURL
        }
        let path = (input as NSString).expandingTildeInPath
        if path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        }
        guard !path.contains("://"), let directory else { return nil }
        return directory.appendingPathComponent(path, isDirectory: true).standardizedFileURL
    }
}
