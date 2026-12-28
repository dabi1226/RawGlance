import AppKit
import ImageIO
import PhotoBrowserCore
import UniformTypeIdentifiers

/// LaunchServices 可能读取无扩展名文件的属性，应用包名称和图标也可能在慢盘上。
/// 右键菜单和简介共用有并发上限的后台队列，只把准备好的选项交回主线程。
enum OpenWithResolver {
    struct Candidate {
        let url: URL
        let name: String
        let icon: NSImage?
        var isDefault: Bool
    }

    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "PhotoBrowser.openWith"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 2
        return queue
    }()

    static func load(for file: URL, isDirectory: Bool = false,
                     completion: @escaping @MainActor ([Candidate]) -> Void) -> Operation {
        let request = BlockOperation()
        request.addExecutionBlock { [weak request] in
            guard let request, !request.isCancelled else { return }
            let result = resolve(for: file, isDirectory: isDirectory, request: request)
            DispatchQueue.main.async {
                guard !request.isCancelled else { return }
                completion(result)
            }
        }
        queue.addOperation(request)
        return request
    }

    static func contentType(forExtension ext: String) -> UTType? {
        let cleaned = ext.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleaned.isEmpty else { return nil }
        return UTType(filenameExtension: cleaned)
    }

    private static func applicationName(for appURL: URL) -> String {
        if let bundle = Bundle(url: appURL) {
            if let display = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
               !display.isEmpty {
                return display
            }
            if let name = bundle.object(forInfoDictionaryKey: "CFBundleName") as? String,
               !name.isEmpty {
                return name
            }
        }
        let raw = FileManager.default.displayName(atPath: appURL.path)
        return raw.hasSuffix(".app") ? String(raw.dropLast(4)) : appURL.deletingPathExtension().lastPathComponent
    }

    private static func candidate(for url: URL, isDefault: Bool) -> Candidate {
        let icon = NSWorkspace.shared.icon(forFile: url.path).copy() as? NSImage
        icon?.size = NSSize(width: 16, height: 16)
        return Candidate(url: url, name: applicationName(for: url), icon: icon, isDefault: isDefault)
    }

    static func describe(_ application: URL, completion: @escaping @MainActor (Candidate) -> Void) {
        queue.addOperation {
            let result = candidate(for: application, isDefault: false)
            DispatchQueue.main.async { completion(result) }
        }
    }

    private static func resolve(for file: URL, isDirectory: Bool, request: Operation) -> [Candidate] {
        let workspace = NSWorkspace.shared
        let preferred: URL?
        var applications: [URL]
        if let type = isDirectory ? UTType.folder : contentType(forExtension: file.pathExtension) {
            preferred = workspace.urlForApplication(toOpen: type)
            applications = workspace.urlsForApplications(toOpen: type)
        } else if file.pathExtension.isEmpty {
            preferred = workspace.urlForApplication(toOpen: file)
            guard !request.isCancelled else { return [] }
            applications = workspace.urlsForApplications(toOpen: file)
        } else {
            return []
        }
        if let preferred { applications.insert(preferred, at: 0) }
        var seen = Set<String>()
        var result: [Candidate] = []
        for url in applications {
            guard !request.isCancelled else { return [] }
            let app = url.browsingDirectoryURL
            guard seen.insert(app.path).inserted else { continue }
            result.append(candidate(for: app, isDefault: preferred != nil && result.isEmpty))
        }
        return result.sorted {
            if $0.isDefault != $1.isDefault { return $0.isDefault }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    static func localizedKindDescription(for item: MediaItem) -> String {
        if item.isDirectory { return L("文件夹") }
        let ext = item.url.pathExtension
        if let utType = contentType(forExtension: ext),
           let localized = utType.localizedDescription, !localized.isEmpty {
            return ext.isEmpty ? localized : L("%@（.%@）", localized, ext.uppercased())
        }
        if !ext.isEmpty {
            return "\(ext.uppercased()) \(item.kind.localizedName)"
        }
        return item.kind.localizedName
    }
}

private final class FlippedStackDocumentView: NSView {
    override var isFlipped: Bool { true }
}

private final class FileInfoPanelWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) {
        performClose(sender)
    }
}

/// Snapshot of the rows selected at invocation, with no filesystem lookups.
/// Large groups are processed on a cancellable worker in one pass.
private struct SelectionSummary {
    var urls = [URL]()
    var folders = [URL]()
    var kinds: [MediaKind: Int] = [:]
    var total: Int64? = 0
    var earliest: Date
    var latest: Date
    var sameExtension = true

    init?(_ items: [MediaItem], cancelled: () -> Bool = { false }) {
        guard let first = items.first else { return nil }
        earliest = first.created
        latest = first.modified
        let suffix = first.url.pathExtension.lowercased()
        sameExtension = !suffix.isEmpty
        urls.reserveCapacity(items.count)
        for (index, item) in items.enumerated() {
            if index.isMultiple(of: 256), cancelled() { return nil }
            urls.append(item.url)
            earliest = min(earliest, item.created)
            latest = max(latest, item.modified)
            if item.isDirectory {
                folders.append(item.url)
                sameExtension = false
                continue
            }
            if sameExtension, item.url.pathExtension.lowercased() != suffix { sameExtension = false }
            kinds[item.kind, default: 0] += 1
            if let bytes = total {
                total = item.size >= 0 && item.size <= Int64.max - bytes ? bytes + item.size : nil
            }
        }
    }
}

/// 原生「简介」面板：支持单文件、文件夹、当前目录及多选项目汇总，并可修改某种文件格式的 macOS 默认打开方式。
@MainActor
final class FileInfoWindowController: NSObject, NSWindowDelegate {
    static let shared = FileInfoWindowController()

    typealias ApplicationCompletion = @MainActor ([OpenWithResolver.Candidate]) -> Void
    var applicationLookup: (URL, @escaping ApplicationCompletion) -> Operation = {
        OpenWithResolver.load(for: $0, completion: $1)
    }

    /// 可在测试中替换，避免单元测试篡改用户本机真实的 LaunchServices 默认应用设置。
    var defaultAppSetter: (URL, UTType, @escaping @Sendable (Error?) -> Void) -> Void = { appURL, utType, completion in
        NSWorkspace.shared.setDefaultApplication(at: appURL, toOpen: utType, completion: completion)
    }

    private var window: FileInfoPanelWindow?
    private weak var browser: BrowserController?
    private var generation = 0
    private let metadataOwner = UUID()
    private let preview = AuxiliaryPreview()
    private var videoInfoToken: VideoPosterStore.InfoToken?

    // Header views
    private let previewImageView = NSImageView()
    private let titleLabel = BrowserTextField(wrappingLabelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")

    // Sections
    private let rootStack = NSStackView()
    private var generalCard: NSView!
    private let generalRowsStack = NSStackView()
    private let pathActionsRow = NSStackView()
    private let copyPathButton = NSButton()
    private let revealFinderButton = NSButton()

    private var mediaSpecsCard: NSView!
    private let mediaSpecsRowsStack = NSStackView()

    private var openWithCard: NSView!
    private let appPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let changeAllButton = NSButton()
    private let openNowButton = NSButton()
    private let openWithFeedbackLabel = NSTextField(wrappingLabelWithString: "")

    // State for current target
    private var targetFileURLs: [URL] = []
    private var summaryLookup: BlockOperation?
    private static let summaries = lookupQueue("selection-info")
    private var revealURLs: [URL] = []
    private var currentUTType: UTType?
    private var currentExtension: String = ""
    private var currentDefaultAppURL: URL?
    private var openWithLookup: Operation?
    private var applications: [OpenWithResolver.Candidate] = []
    private var selectedAppIndex: Int = 0
    private var recordedSummaryFields: [(label: String, value: String)] = []
    private var dynamicValueFields: [String: NSTextField] = [:]

    private struct SizeRequest {
        let roots: [URL]
        let initial: FolderSize
        let queue: OperationQueue
        let label: String
        let button: NSButton
        let countsRow: NSView
    }
    private var sizeRequest: SizeRequest?
    private var sizeOperation: BlockOperation?
    private var volumeLookup: BlockOperation?
    // Each walk is serial. A cancelled syscall can drain alongside its successor.
    // Even two stalled SMB calls must not block a new local target.
    private static let networkSizes = lookupQueue("network-size")
    private static let localSizes = lookupQueue("local-size")
    private static let volumeQueries = lookupQueue("volume-info")
    private static func lookupQueue(_ name: String) -> OperationQueue {
        let queue = OperationQueue()
        queue.name = "PhotoBrowser." + name
        queue.qualityOfService = .utility
        queue.maxConcurrentOperationCount = 2
        return queue
    }
    var measureFolders: (FolderSize, [URL], () -> Bool, (FolderSize) -> Void) throws -> FolderSize = {
        try $0.measuring($1, shouldContinue: $2, progress: $3)
    }

    private static let otherMenuTag = 999_001
    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()
    private static let exactNumberFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        return f
    }()
    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    // MARK: - Public entry points

    private func beginPresentation(in browser: BrowserController) -> Bool {
        self.browser = browser
        ensureWindow()
        let wasMeasuring = sizeOperation != nil
        generation &+= 1
        cancelLookups()
        resetCommonState()
        return wasMeasuring
    }

    func show(items: [MediaItem], directory: URL?, browser: BrowserController) {
        if items.isEmpty {
            if let directory {
                showCurrentDirectory(directory, items: browser.session.unfilteredItems,
                                     volume: browser.session.volume, browser: browser)
            }
            return
        }
        let continuing = beginPresentation(in: browser)
        let token = generation

        if items.count == 1, let only = items.first {
            if only.isDirectory {
                configureForDirectory(url: only.url, item: only, continuing: continuing,
                                      volume: browser.session.volume, token: token)
            } else {
                configureForSingleFile(only, volume: browser.session.volume, token: token)
            }
        } else {
            configureForMultipleItems(items, directory: directory, continuing: continuing,
                                      volume: browser.session.volume, token: token)
        }
        presentWindow()
    }

    func showCurrentDirectory(_ directory: URL, items: [MediaItem]?, volume: VolumeKind, browser: BrowserController) {
        let continuing = beginPresentation(in: browser)
        configureForDirectory(url: directory, knownCount: browser.session.isLoading ? nil : items?.count,
                              continuing: continuing, volume: volume, token: generation)
        presentWindow()
    }

    // MARK: - Window construction

    private func ensureWindow() {
        guard window == nil else { return }
        let win = FileInfoPanelWindow(
            contentRect: NSRect(x: 0, y: 0, width: 412, height: 540),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.minSize = NSSize(width: 380, height: 360)
        win.maxSize = NSSize(width: 560, height: 920)
        win.isReleasedWhenClosed = false
        win.delegate = self

        let scroll = NSScrollView(frame: win.contentView?.bounds ?? .zero)
        scroll.autoresizingMask = [.width, .height]
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.backgroundColor = Theme.chrome

        let doc = FlippedStackDocumentView()
        doc.translatesAutoresizingMaskIntoConstraints = false

        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 12
        rootStack.detachesHiddenViews = true
        rootStack.translatesAutoresizingMaskIntoConstraints = false

        let headerCard = buildHeaderView()
        generalCard = buildSectionCard(title: L("通用"), content: buildGeneralContent())
        mediaSpecsCard = buildSectionCard(title: L("更多信息"), content: mediaSpecsRowsStack)
        openWithCard = buildSectionCard(title: L("打开方式"), content: buildOpenWithContent())

        mediaSpecsRowsStack.orientation = .vertical
        mediaSpecsRowsStack.alignment = .leading
        mediaSpecsRowsStack.spacing = 6
        mediaSpecsRowsStack.translatesAutoresizingMaskIntoConstraints = false

        for card in [headerCard, generalCard!, mediaSpecsCard!, openWithCard!] {
            rootStack.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true
        }

        doc.addSubview(rootStack)
        scroll.documentView = doc
        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: doc.topAnchor, constant: 14),
            rootStack.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 14),
            rootStack.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -14),
            rootStack.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -16),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor)
        ])

        win.contentView = scroll
        win.center()
        window = win
    }

    private func presentWindow() {
        guard let window else { return }
        window.layoutIfNeeded()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func buildHeaderView() -> NSView {
        let box = NSView()
        box.translatesAutoresizingMaskIntoConstraints = false

        previewImageView.translatesAutoresizingMaskIntoConstraints = false
        previewImageView.imageScaling = .scaleProportionallyUpOrDown
        previewImageView.wantsLayer = true
        previewImageView.layer?.cornerRadius = 8
        previewImageView.layer?.masksToBounds = true

        titleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        titleLabel.textColor = Theme.primaryText
        titleLabel.isSelectable = true
        titleLabel.maximumNumberOfLines = 3
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        subtitleLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
        subtitleLabel.textColor = Theme.secondaryText
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        let textStack = NSStackView(views: [titleLabel, subtitleLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 3
        textStack.translatesAutoresizingMaskIntoConstraints = false

        box.addSubview(previewImageView)
        box.addSubview(textStack)
        NSLayoutConstraint.activate([
            previewImageView.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 2),
            previewImageView.topAnchor.constraint(equalTo: box.topAnchor, constant: 2),
            previewImageView.bottomAnchor.constraint(lessThanOrEqualTo: box.bottomAnchor, constant: -2),
            previewImageView.widthAnchor.constraint(equalToConstant: 56),
            previewImageView.heightAnchor.constraint(equalToConstant: 56),
            textStack.leadingAnchor.constraint(equalTo: previewImageView.trailingAnchor, constant: 12),
            textStack.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -2),
            textStack.centerYAnchor.constraint(equalTo: previewImageView.centerYAnchor)
        ])
        return box
    }

    private func buildGeneralContent() -> NSView {
        generalRowsStack.orientation = .vertical
        generalRowsStack.alignment = .leading
        generalRowsStack.spacing = 6
        generalRowsStack.translatesAutoresizingMaskIntoConstraints = false

        copyPathButton.title = L("复制路径")
        copyPathButton.bezelStyle = .rounded
        copyPathButton.controlSize = .small
        copyPathButton.font = .systemFont(ofSize: 11)
        copyPathButton.target = self
        copyPathButton.action = #selector(copyPathPressed)

        revealFinderButton.title = L("在访达中显示")
        revealFinderButton.bezelStyle = .rounded
        revealFinderButton.controlSize = .small
        revealFinderButton.font = .systemFont(ofSize: 11)
        revealFinderButton.target = self
        revealFinderButton.action = #selector(revealPressed)

        pathActionsRow.setViews([copyPathButton, revealFinderButton], in: .leading)
        pathActionsRow.orientation = .horizontal
        pathActionsRow.spacing = 8
        pathActionsRow.translatesAutoresizingMaskIntoConstraints = false

        let wrapper = NSStackView(views: [generalRowsStack, pathActionsRow])
        wrapper.orientation = .vertical
        wrapper.alignment = .leading
        wrapper.spacing = 10
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        generalRowsStack.widthAnchor.constraint(equalTo: wrapper.widthAnchor).isActive = true
        return wrapper
    }

    private func buildOpenWithContent() -> NSView {
        appPopup.target = self
        appPopup.action = #selector(openWithPopupChanged(_:))
        appPopup.translatesAutoresizingMaskIntoConstraints = false

        changeAllButton.title = L("全部更改…")
        changeAllButton.bezelStyle = .rounded
        changeAllButton.controlSize = .regular
        changeAllButton.target = self
        changeAllButton.action = #selector(changeAllPressed)
        changeAllButton.toolTip = L("更改此类文件的默认打开方式")

        openNowButton.title = L("用此应用打开")
        openNowButton.bezelStyle = .rounded
        openNowButton.controlSize = .regular
        openNowButton.target = self
        openNowButton.action = #selector(openWithSelectedPressed)

        let buttons = NSStackView(views: [changeAllButton, openNowButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        buttons.translatesAutoresizingMaskIntoConstraints = false

        openWithFeedbackLabel.font = .systemFont(ofSize: 11)
        openWithFeedbackLabel.textColor = Theme.secondaryText
        openWithFeedbackLabel.isHidden = true
        openWithFeedbackLabel.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [appPopup, buttons, openWithFeedbackLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        appPopup.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        openWithFeedbackLabel.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        return stack
    }

    private func buildSectionCard(title: String, content: NSView) -> NSView {
        let outer = NSStackView()
        outer.orientation = .vertical
        outer.alignment = .leading
        outer.spacing = 6
        outer.translatesAutoresizingMaskIntoConstraints = false

        let heading = NSTextField(labelWithString: title)
        heading.font = .systemFont(ofSize: 11.5, weight: .semibold)
        heading.textColor = Theme.secondaryText

        let card = AppearanceAwareView()
        card.fillColor = NSColor.controlBackgroundColor
        card.borderColor = NSColor.separatorColor.withAlphaComponent(0.45)
        card.layer?.cornerRadius = 10
        card.layer?.borderWidth = 0.5
        card.translatesAutoresizingMaskIntoConstraints = false

        content.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: card.topAnchor, constant: 10),
            content.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            content.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            content.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10)
        ])

        outer.addArrangedSubview(heading)
        outer.addArrangedSubview(card)
        card.widthAnchor.constraint(equalTo: outer.widthAnchor).isActive = true
        return outer
    }

    // MARK: - Row helpers

    private func clearStack(_ stack: NSStackView) {
        for view in stack.arrangedSubviews {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
    }

    private static let keyColumnWidth: CGFloat = {
        let font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        let labels = [L("种类"), L("大小"), L("位置"), L("创建时间"), L("修改时间"), L("存储卷"),
                      L("包含"), L("所选项目"), L("总大小"), L("时间范围"), L("媒体信息"), L("规格"), L("帧尺寸"),
                      L("时长"), L("尺寸"), L("相机"), L("镜头"), L("曝光"), L("色彩空间"), L("拍摄时间")]
        let width = labels.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        return min(116, max(66, ceil(width) + 5))
    }()

    @discardableResult
    private func addKeyValueRow(to stack: NSStackView, label: String, value: String,
                                record: Bool = true, button: NSButton? = nil) -> NSTextField {
        if record {
            recordedSummaryFields.append((label: label, value: value))
        }
        let keyField = NSTextField(wrappingLabelWithString: label)
        keyField.font = .systemFont(ofSize: 11.5, weight: .medium)
        keyField.textColor = Theme.secondaryText
        keyField.alignment = .right
        keyField.translatesAutoresizingMaskIntoConstraints = false
        keyField.widthAnchor.constraint(equalToConstant: Self.keyColumnWidth).isActive = true

        let valueField = BrowserTextField(wrappingLabelWithString: value)
        valueField.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        valueField.textColor = Theme.primaryText
        valueField.isSelectable = true
        valueField.lineBreakMode = .byCharWrapping
        valueField.translatesAutoresizingMaskIntoConstraints = false
        valueField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let row = NSStackView(views: [keyField, valueField])
        if let button {
            row.detachesHiddenViews = true
            row.addArrangedSubview(button)
        }
        row.orientation = .horizontal
        row.alignment = .firstBaseline
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        if record { dynamicValueFields[label] = valueField }
        return valueField
    }

    private func updateRecordedField(label: String, value: String) {
        dynamicValueFields[label]?.stringValue = value
        if let idx = recordedSummaryFields.firstIndex(where: { $0.label == label }) {
            recordedSummaryFields[idx] = (label: label, value: value)
        } else {
            recordedSummaryFields.append((label: label, value: value))
        }
    }

    private static func formattedByteSize(_ bytes: Int64, complete: Bool = true) -> String {
        let exact = exactNumberFormatter.string(from: NSNumber(value: bytes)) ?? "\(bytes)"
        if bytes < 1_000 { return bytes == 1 ? L("1 字节") : L("%@ 字节", exact) }
        let human = byteFormatter.string(fromByteCount: bytes)
        return complete ? L("%@（%@ 字节）", human, exact) : human
    }

    // MARK: - Folder size

    private func cancelLookups() {
        preview.cancel()
        summaryLookup?.cancel()
        summaryLookup = nil
        MetadataStore.shared.cancelPending(for: metadataOwner)
        videoInfoToken = nil
        sizeOperation?.cancel()
        sizeOperation = nil
        sizeRequest = nil
        volumeLookup?.cancel()
        volumeLookup = nil
        openWithLookup?.cancel()
        openWithLookup = nil
    }

    func windowWillClose(_ notification: Notification) {
        generation &+= 1
        cancelLookups()
    }

    private func addFolderSize(roots: [URL], initial: FolderSize, label: String,
                               volume: VolumeKind, continuing: Bool) {
        let button = NSButton(title: L("计算总大小"), target: self, action: #selector(sizeButtonPressed))
        button.controlSize = .small
        button.bezelStyle = .rounded
        let size = addKeyValueRow(to: generalRowsStack, label: label, value: "", button: button)
        size.isHidden = true
        addKeyValueRow(to: generalRowsStack, label: L("包含"), value: "")
        guard let countsRow = generalRowsStack.arrangedSubviews.last else { return }
        countsRow.isHidden = true
        let automatic = (volume == .local || volume == .removable)
            && browser?.session.containsNetworkFolder(roots) == false
        sizeRequest = SizeRequest(roots: roots, initial: initial,
                                  queue: automatic ? Self.localSizes : Self.networkSizes,
                                  label: label, button: button, countsRow: countsRow)
        // A fresh network inquiry is opt-in. Switching during a calculation transfers
        // that intent to the new target only; closing the panel always clears it.
        if continuing || automatic { startMeasuring() }
    }

    @objc private func sizeButtonPressed() {
        guard let request = sizeRequest else { return }
        if let sizeOperation {
            sizeOperation.cancel()
            self.sizeOperation = nil
            request.countsRow.isHidden = true
            updateRecordedField(label: request.label, value: "")
            updateRecordedField(label: L("包含"), value: "")
            dynamicValueFields[request.label]?.isHidden = true
            request.button.title = L("计算总大小")
        } else {
            startMeasuring()
        }
    }

    private func startMeasuring() {
        guard let request = sizeRequest, sizeOperation == nil else { return }
        let operation = BlockOperation()
        sizeOperation = operation
        let measure = measureFolders, roots = request.roots, initial = request.initial
        dynamicValueFields[request.label]?.isHidden = false
        updateRecordedField(label: request.label, value: L("正在计算…"))
        request.countsRow.isHidden = true
        request.button.title = L("停止")
        operation.addExecutionBlock { [weak self, weak operation] in
            guard let operation, !operation.isCancelled else { return }
            let publish: (FolderSize, Bool) -> Void = { [weak self] result, finished in
                DispatchQueue.main.async {
                    guard let self, self.sizeOperation === operation, !operation.isCancelled else { return }
                    self.displaySize(result, finished: finished)
                }
            }
            do {
                let result = try measure(initial, roots, { !operation.isCancelled }) { publish($0, false) }
                if !operation.isCancelled { publish(result, true) }
            } catch {
                guard !operation.isCancelled else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.sizeOperation === operation, let request = self.sizeRequest else { return }
                    self.sizeOperation = nil
                    self.updateRecordedField(label: request.label, value: L("无法读取目录内容"))
                    request.button.title = L("重试")
                }
            }
        }
        request.queue.addOperation(operation)
    }

    private func displaySize(_ total: FolderSize, finished: Bool) {
        guard let request = sizeRequest else { return }
        let files = total.files == 1 ? L("1 个文件") : L("%@ 个文件", String(total.files))
        let folders = total.folders == 1 ? L("1 个文件夹") : L("%@ 个文件夹", String(total.folders))
        let count = total.folders == 0 ? files : L("%@、%@", files, folders)
        request.countsRow.isHidden = total.files == 0 && (total.isIncomplete || !finished) && total.folders == 0
        updateRecordedField(label: L("包含"), value: count)
        guard finished else { return }
        sizeOperation = nil
        let size = Self.formattedByteSize(total.bytes, complete: !total.isIncomplete)
        if total.isIncomplete {
            updateRecordedField(label: request.label, value: total.files == 0
                                ? L("无法读取目录内容") : L("%@（统计不完整）", size))
            request.button.title = L("重试")
        } else {
            updateRecordedField(label: request.label, value: size)
            request.button.isHidden = true
            if request.initial.folders > 0 {
                subtitleLabel.stringValue = L("共 %@", Self.byteFormatter.string(fromByteCount: total.bytes))
            }
        }
    }

    // MARK: - Configurations

    private func resetCommonState() {
        targetFileURLs = []
        revealURLs = []
        copyPathButton.isEnabled = true
        revealFinderButton.isEnabled = true
        applications.removeAll()
        appPopup.removeAllItems()
        currentDefaultAppURL = nil
        currentUTType = nil
        selectedAppIndex = -1
        syncOpenWithButtons()
        recordedSummaryFields.removeAll()
        dynamicValueFields.removeAll()
        clearStack(generalRowsStack)
        clearStack(mediaSpecsRowsStack)
        openWithFeedbackLabel.stringValue = ""
        openWithFeedbackLabel.isHidden = true
    }

    private func configureForSingleFile(_ item: MediaItem, volume: VolumeKind, token: Int) {
        window?.title = L("%@ 简介", item.name)
        targetFileURLs = [item.url]
        revealURLs = [item.url]

        let kindText = OpenWithResolver.localizedKindDescription(for: item)
        titleLabel.stringValue = item.name
        subtitleLabel.stringValue = "\(item.kind.localizedName) · \(Self.byteFormatter.string(fromByteCount: item.size))"
        applyPreviewIcon(for: item, token: token, volume: volume)

        addKeyValueRow(to: generalRowsStack, label: L("种类"), value: kindText)
        addKeyValueRow(to: generalRowsStack, label: L("大小"), value: Self.formattedByteSize(item.size))
        addKeyValueRow(to: generalRowsStack, label: L("位置"), value: item.url.deletingLastPathComponent().path)
        addKeyValueRow(to: generalRowsStack, label: L("创建时间"), value: Self.dateFormatter.string(from: item.created))
        addKeyValueRow(to: generalRowsStack, label: L("修改时间"), value: Self.dateFormatter.string(from: item.modified))
        addKeyValueRow(to: generalRowsStack, label: L("存储卷"), value: volume == .network ? L("网络共享卷") : L("本地磁盘"))
        probeVolumeDetailsAsync(for: item.url, fallbackVolume: volume, token: token)

        if item.kind.isMedia {
            mediaSpecsCard.isHidden = false
            populateMediaSpecsAsync(for: item, token: token)
        } else {
            mediaSpecsCard.isHidden = true
        }

        openWithCard.isHidden = false
        configureOpenWith(for: item.url)
    }

    private func configureForDirectory(url: URL, item: MediaItem? = nil, knownCount: Int? = nil,
                                       continuing: Bool, volume: VolumeKind, token: Int) {
        let folderURL = url.browsingDirectoryURL
        let name = item?.name ?? (folderURL.lastPathComponent.isEmpty ? folderURL.path : folderURL.lastPathComponent)
        window?.title = L("%@ 简介", name)
        targetFileURLs = []
        revealURLs = [folderURL]

        previewImageView.image = NSImage(systemSymbolName: "folder.fill", accessibilityDescription: L("文件夹"))?
            .withSymbolConfiguration(.init(pointSize: 40, weight: .regular))
        previewImageView.contentTintColor = Theme.accent
        titleLabel.stringValue = name

        subtitleLabel.stringValue = knownCount.map { $0 == 1 ? L("文件夹 · 当前层 1 项")
            : L("文件夹 · 当前层 %@ 项", String($0)) } ?? L("文件夹")

        addKeyValueRow(to: generalRowsStack, label: L("种类"), value: L("文件夹"))
        addFolderSize(roots: [folderURL], initial: FolderSize(), label: L("大小"),
                      volume: volume, continuing: continuing)
        addKeyValueRow(to: generalRowsStack, label: L("位置"), value: folderURL.deletingLastPathComponent().path)
        if let item {
            addKeyValueRow(to: generalRowsStack, label: L("创建时间"), value: Self.dateFormatter.string(from: item.created))
            addKeyValueRow(to: generalRowsStack, label: L("修改时间"), value: Self.dateFormatter.string(from: item.modified))
        }
        addKeyValueRow(to: generalRowsStack, label: L("存储卷"), value: volume == .network ? L("网络共享卷") : L("本地磁盘"))

        mediaSpecsCard.isHidden = true
        openWithCard.isHidden = true

        probeVolumeDetailsAsync(for: folderURL, fallbackVolume: volume, token: token)
    }

    private func configureForMultipleItems(_ items: [MediaItem], directory: URL?, continuing: Bool,
                                           volume: VolumeKind, token: Int) {
        window?.title = L("%@ 个项目 简介", String(items.count))
        titleLabel.stringValue = L("已选 %@ 个项目", String(items.count))
        previewImageView.image = NSImage(systemSymbolName: "square.stack.3d.up.fill",
                                         accessibilityDescription: L("多个项目"))?
            .withSymbolConfiguration(.init(pointSize: 38, weight: .regular))
        previewImageView.contentTintColor = Theme.accent
        mediaSpecsCard.isHidden = true
        openWithCard.isHidden = true
        guard items.count > 1024 else {
            if let summary = SelectionSummary(items) {
                render(summary, in: directory, continuing: continuing, volume: volume, token: token)
            }
            return
        }
        copyPathButton.isEnabled = false
        revealFinderButton.isEnabled = false
        subtitleLabel.stringValue = L("正在读取…")
        let job = BlockOperation()
        summaryLookup = job
        job.addExecutionBlock { [weak job, weak self] in
            guard let job, let summary = SelectionSummary(items, cancelled: { job.isCancelled }) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == token, self.summaryLookup === job, !job.isCancelled else { return }
                self.summaryLookup = nil
                self.render(summary, in: directory, continuing: continuing, volume: volume, token: token)
            }
        }
        Self.summaries.addOperation(job)
    }

    private func render(_ summary: SelectionSummary, in directory: URL?, continuing: Bool,
                        volume: VolumeKind, token: Int) {
        let folders = summary.folders.count
        let parentPath = (directory ?? summary.urls.first?.deletingLastPathComponent())?.browsingPath ?? ""
        revealURLs = summary.urls
        copyPathButton.isEnabled = true
        revealFinderButton.isEnabled = true
        subtitleLabel.stringValue = ""
        if folders == 0, let total = summary.total {
            subtitleLabel.stringValue = L("共 %@", Self.byteFormatter.string(fromByteCount: total))
        }
        var parts: [String] = []
        let imageCount = summary.kinds[.image, default: 0]
        let rawCount = summary.kinds[.raw, default: 0]
        let videoCount = summary.kinds[.video, default: 0]
        let audioCount = summary.kinds[.audio, default: 0]
        let otherCount = summary.kinds[.other, default: 0]
        if imageCount > 0 { parts.append(imageCount == 1 ? L("1 张图片") : L("%@ 张图片", String(imageCount))) }
        if rawCount > 0 { parts.append(rawCount == 1 ? L("1 张 RAW") : L("%@ 张 RAW", String(rawCount))) }
        if videoCount > 0 { parts.append(videoCount == 1 ? L("1 个视频") : L("%@ 个视频", String(videoCount))) }
        if audioCount > 0 { parts.append(audioCount == 1 ? L("1 个音频") : L("%@ 个音频", String(audioCount))) }
        if otherCount > 0 { parts.append(otherCount == 1 ? L("1 个其他文件") : L("%@ 个其他文件", String(otherCount))) }
        if folders > 0 { parts.append(folders == 1 ? L("1 个文件夹") : L("%@ 个文件夹", String(folders))) }

        addKeyValueRow(to: generalRowsStack, label: folders > 0 ? L("所选项目") : L("包含"),
                       value: parts.joined(separator: " · "))
        if let total = summary.total {
            if folders > 0 {
                addFolderSize(roots: summary.folders,
                              initial: FolderSize(files: summary.urls.count - folders, folders: folders, bytes: total),
                              label: L("总大小"), volume: volume, continuing: continuing)
            } else {
                addKeyValueRow(to: generalRowsStack, label: L("总大小"), value: Self.formattedByteSize(total))
            }
        } else {
            addKeyValueRow(to: generalRowsStack, label: L("总大小"), value: L("无法计算总大小"))
        }
        if !parentPath.isEmpty {
            addKeyValueRow(to: generalRowsStack, label: L("位置"), value: parentPath)
        }
        addKeyValueRow(to: generalRowsStack, label: L("时间范围"),
                       value: L("%@ 至\n%@", Self.dateFormatter.string(from: summary.earliest),
                                Self.dateFormatter.string(from: summary.latest)))
        addKeyValueRow(to: generalRowsStack, label: L("存储卷"), value: volume == .network ? L("网络共享卷") : L("本地磁盘"))
        if let first = summary.urls.first {
            probeVolumeDetailsAsync(for: first, fallbackVolume: volume, token: token)
            if folders == 0, summary.sameExtension {
                targetFileURLs = summary.urls
                openWithCard.isHidden = false
                configureOpenWith(for: first)
            }
        }
    }

    // MARK: - Preview, Volume & Media Specs (Zero Main-Thread I/O)

    private func applyPreviewIcon(for item: MediaItem, token: Int, volume: VolumeKind) {
        previewImageView.contentTintColor = nil
        let version = item.version
        if let cached = ThumbnailMemoryStore.shared.preview(url: item.url, version: version, edge: 128)?.image {
            previewImageView.image = NSImage(cgImage: cached, size: NSSize(width: 56, height: 56))
            return
        }
        if let docIcon = MediaIcon.documentIcon(for: item) {
            previewImageView.image = docIcon
        } else {
            previewImageView.image = NSImage(systemSymbolName: MediaIcon.symbolName(for: item),
                                             accessibilityDescription: item.kind.localizedName)?
                .withSymbolConfiguration(.init(pointSize: 34, weight: .regular))
            previewImageView.contentTintColor = Theme.secondaryText
        }
        guard item.kind.hasPoster else { return }
        preview.load(item, edge: 256, volume: volume) { [weak self] image in
            guard let self, self.generation == token, let image else { return }
            self.previewImageView.contentTintColor = nil
            self.previewImageView.image = NSImage(cgImage: image, size: NSSize(width: 56, height: 56))
        }
    }

    private func probeVolumeDetailsAsync(for url: URL, fallbackVolume: VolumeKind, token: Int) {
        let fallbackIsLocal = (fallbackVolume == .local)
        let operation = BlockOperation()
        volumeLookup = operation
        operation.addExecutionBlock { [weak self, weak operation] in
            guard let operation, !operation.isCancelled else { return }
            let keys: Set<URLResourceKey> = [
                .volumeNameKey, .volumeLocalizedFormatDescriptionKey,
                .volumeIsLocalKey, .volumeIsReadOnlyKey, .isWritableKey
            ]
            guard let values = try? url.resourceValues(forKeys: keys), !operation.isCancelled else { return }
            var segments: [String] = []
            if let volName = values.volumeName, !volName.isEmpty {
                segments.append(volName)
            }
            let isLocal = values.volumeIsLocal ?? fallbackIsLocal
            if let format = values.volumeLocalizedFormatDescription, !format.isEmpty {
                segments.append(isLocal ? L("本地磁盘（%@）", format) : L("网络共享（%@）", format))
            } else {
                segments.append(isLocal ? L("本地磁盘") : L("网络共享卷"))
            }
            if values.volumeIsReadOnly == true || values.isWritable == false {
                segments.append(L("只读"))
            } else {
                segments.append(L("可读写"))
            }
            let text = segments.joined(separator: " · ")
            DispatchQueue.main.async {
                guard let self, self.generation == token else { return }
                self.updateRecordedField(label: L("存储卷"), value: text)
            }
        }
        Self.volumeQueries.addOperation(operation)
    }

    private func populateMediaSpecsAsync(for item: MediaItem, token: Int) {
        let stamp = item.version
        if item.kind == .video {
            if let info = VideoPosterStore.shared.cachedInfo(for: item.url, stamp: stamp) {
                renderVideoSpecs(info)
            } else {
                addKeyValueRow(to: mediaSpecsRowsStack, label: L("媒体信息"), value: L("正在读取…"), record: false)
                let request = VideoPosterStore.InfoToken()
                videoInfoToken = request
                VideoPosterStore.shared.info(for: item.url, stamp: stamp, token: request) { [weak self] info in
                    guard let self, self.generation == token else { return }
                    self.videoInfoToken = nil
                    self.clearStack(self.mediaSpecsRowsStack)
                    if let info {
                        self.renderVideoSpecs(info)
                    } else {
                        self.mediaSpecsCard.isHidden = true
                    }
                }
            }
            return
        }

        if let cached = MetadataStore.shared.cached(for: item.url, stamp: stamp),
           case .success(let meta) = cached {
            renderExifSpecs(meta)
            return
        }

        addKeyValueRow(to: mediaSpecsRowsStack, label: L("规格"), value: L("正在读取头部信息…"), record: false)
        if MetadataStore.shared.isAvailable {
            MetadataStore.shared.request(for: item.url, stamp: stamp, owner: metadataOwner) { [weak self] result in
                guard let self, self.generation == token else { return }
                if case .success(let meta) = result {
                    self.clearStack(self.mediaSpecsRowsStack)
                    self.renderExifSpecs(meta)
                } else {
                    self.probeImageIOHeaderSpecsAsync(url: item.url, token: token)
                }
            }
        } else {
            probeImageIOHeaderSpecsAsync(url: item.url, token: token)
        }
    }

    private func renderVideoSpecs(_ info: VideoPosterInfo) {
        if info.pixelSize.width > 0, info.pixelSize.height > 0 {
            addKeyValueRow(to: mediaSpecsRowsStack, label: L("帧尺寸"),
                           value: "\(Int(info.pixelSize.width)) × \(Int(info.pixelSize.height))", record: false)
        }
        if info.hasDuration {
            addKeyValueRow(to: mediaSpecsRowsStack, label: L("时长"), value: info.durationText, record: false)
        }
        if mediaSpecsRowsStack.arrangedSubviews.isEmpty {
            mediaSpecsCard.isHidden = true
        }
    }

    private func renderExifSpecs(_ meta: ExifMetadata) {
        func tag(_ names: [String]) -> String? {
            for name in names {
                if let hit = meta.tags.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }),
                   !hit.raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return hit.raw.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            return nil
        }

        if let size = tag(["ImageSize"]) {
            let normalized = size.replacingOccurrences(of: "x", with: " × ")
            addKeyValueRow(to: mediaSpecsRowsStack, label: L("尺寸"), value: normalized, record: false)
        } else if let w = tag(["ExifImageWidth", "ImageWidth"]),
                  let h = tag(["ExifImageHeight", "ImageHeight"]) {
            addKeyValueRow(to: mediaSpecsRowsStack, label: L("尺寸"), value: "\(w) × \(h)", record: false)
        }

        let camera = [tag(["Make"]), tag(["Model"])].compactMap { $0 }.joined(separator: " ")
        if !camera.isEmpty {
            addKeyValueRow(to: mediaSpecsRowsStack, label: L("相机"), value: camera, record: false)
        }
        if let lens = tag(["LensModel", "LensID", "Lens"]) {
            addKeyValueRow(to: mediaSpecsRowsStack, label: L("镜头"), value: lens, record: false)
        }

        var exposure: [String] = []
        if let focal = tag(["FocalLength"]) { exposure.append(focal) }
        if let fNumber = tag(["FNumber", "Aperture"]) {
            exposure.append(fNumber.hasPrefix("f/") ? fNumber : "f/\(fNumber)")
        }
        if let shutter = tag(["ExposureTime", "ShutterSpeed"]) {
            exposure.append(shutter.hasSuffix("s") ? shutter : "\(shutter)s")
        }
        if let iso = tag(["ISO"]) { exposure.append("ISO \(iso)") }
        if !exposure.isEmpty {
            addKeyValueRow(to: mediaSpecsRowsStack, label: L("曝光"), value: exposure.joined(separator: " · "), record: false)
        }

        if let profile = tag(["ProfileDescription", "ColorSpace"]) {
            addKeyValueRow(to: mediaSpecsRowsStack, label: L("色彩空间"), value: profile, record: false)
        }
        if let taken = tag(["DateTimeOriginal", "CreateDate"]) {
            addKeyValueRow(to: mediaSpecsRowsStack, label: L("拍摄时间"), value: taken, record: false)
        }
        if mediaSpecsRowsStack.arrangedSubviews.isEmpty {
            mediaSpecsCard.isHidden = true
        }
    }

    private func probeImageIOHeaderSpecsAsync(url: URL, token: Int) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            // 最多只读前 256 KiB 头部探测宽高与色彩配置，绝不在 SMB 上拉取整张数十 MB 的 RAW。
            guard let head = ThumbnailDecoder.readHead(url: url, limit: 256 * 1024),
                  !head.isEmpty,
                  let source = CGImageSourceCreateWithData(head as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
                DispatchQueue.main.async {
                    guard let self, self.generation == token else { return }
                    self.clearStack(self.mediaSpecsRowsStack)
                    self.mediaSpecsCard.isHidden = true
                }
                return
            }
            let width = props[kCGImagePropertyPixelWidth] as? Int
            let height = props[kCGImagePropertyPixelHeight] as? Int
            let profile = props[kCGImagePropertyProfileName] as? String
            DispatchQueue.main.async {
                guard let self, self.generation == token else { return }
                self.clearStack(self.mediaSpecsRowsStack)
                if let width, let height, width > 0, height > 0 {
                    self.addKeyValueRow(to: self.mediaSpecsRowsStack, label: L("尺寸"),
                                        value: "\(width) × \(height)", record: false)
                }
                if let profile, !profile.isEmpty {
                    self.addKeyValueRow(to: self.mediaSpecsRowsStack, label: L("色彩空间"),
                                        value: profile, record: false)
                }
                if self.mediaSpecsRowsStack.arrangedSubviews.isEmpty {
                    self.mediaSpecsCard.isHidden = true
                }
            }
        }
    }

    // MARK: - Open With & Default App Switching

    private func configureOpenWith(for url: URL) {
        currentExtension = url.pathExtension
        currentUTType = OpenWithResolver.contentType(forExtension: currentExtension)
        appPopup.isEnabled = false
        appPopup.addItem(withTitle: L("正在读取…"))
        let token = generation
        openWithLookup = applicationLookup(url) { [weak self] candidates in
            // 已完成的 Operation 可能还在等主队列交付，cancel() 不再生效。
            // 同一文件已手动指定应用时也必须丢弃这批旧候选。
            guard let self, self.generation == token, self.openWithLookup != nil else { return }
            self.openWithLookup = nil
            self.currentDefaultAppURL = candidates.first(where: \.isDefault)?.url
            self.rebuildOpenWithMenu(candidates: candidates, selecting: self.currentDefaultAppURL)
        }
    }

    private func rebuildOpenWithMenu(candidates: [OpenWithResolver.Candidate], selecting preferredURL: URL?) {
        applications = candidates
        appPopup.isEnabled = true
        let menu = NSMenu()
        for (index, candidate) in candidates.enumerated() {
            let title = candidate.isDefault ? L("%@（默认）", candidate.name) : candidate.name
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.image = candidate.icon
            item.tag = index
            menu.addItem(item)
            if index == 0, candidate.isDefault, candidates.count > 1 {
                menu.addItem(.separator())
            }
        }
        if !candidates.isEmpty {
            menu.addItem(.separator())
        }
        let other = NSMenuItem(title: L("其他…"), action: nil, keyEquivalent: "")
        other.tag = Self.otherMenuTag
        menu.addItem(other)

        appPopup.menu = menu

        if let preferredURL,
           let idx = applications.firstIndex(where: { $0.url == preferredURL }) {
            selectedAppIndex = idx
            appPopup.selectItem(withTag: idx)
        } else if !applications.isEmpty {
            selectedAppIndex = 0
            appPopup.selectItem(withTag: 0)
        } else {
            selectedAppIndex = -1
        }
        syncOpenWithButtons()
    }

    private var currentlySelectedAppURL: URL? {
        guard applications.indices.contains(selectedAppIndex) else { return nil }
        return applications[selectedAppIndex].url
    }

    private func syncOpenWithButtons() {
        let selected = currentlySelectedAppURL
        openNowButton.isEnabled = (selected != nil && !targetFileURLs.isEmpty)
        if let selected, let currentUTType, !currentUTType.isDynamic {
            changeAllButton.isEnabled = (selected != currentDefaultAppURL)
        } else {
            changeAllButton.isEnabled = false
        }
    }

    @objc private func openWithPopupChanged(_ sender: NSPopUpButton) {
        guard let item = sender.selectedItem else { return }
        if item.tag == Self.otherMenuTag {
            // 先恢复原选中项，等用户在面板中选定应用后再切换。
            if selectedAppIndex >= 0 {
                appPopup.selectItem(withTag: selectedAppIndex)
            }
            chooseOtherApplication()
            return
        }
        guard applications.indices.contains(item.tag) else { return }
        selectedAppIndex = item.tag
        openWithFeedbackLabel.isHidden = true
        syncOpenWithButtons()
    }

    private func chooseOtherApplication() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = L("选择用于打开此类文件的应用程序")
        panel.prompt = L("选择")
        let token = generation
        let handleSelection: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, self.generation == token, response == .OK, let picked = panel.url else { return }
            self.selectOrInsertCustomApplication(picked)
        }
        if let window {
            panel.beginSheetModal(for: window, completionHandler: handleSelection)
        } else {
            panel.begin(completionHandler: handleSelection)
        }
    }

    func selectOrInsertCustomApplication(_ appURL: URL) {
        let app = appURL.browsingDirectoryURL
        openWithLookup?.cancel()
        openWithLookup = nil
        if let existing = applications.firstIndex(where: { $0.url == app }) {
            selectedAppIndex = existing
            appPopup.selectItem(withTag: existing)
            syncOpenWithButtons()
            return
        }
        let entry = OpenWithResolver.Candidate(url: app, name: app.deletingPathExtension().lastPathComponent,
                                               icon: nil, isDefault: app == currentDefaultAppURL)
        rebuildOpenWithMenu(candidates: applications + [entry], selecting: app)
        // 选中的应用立即可用。名称和图标晚到时不能抢回选区或改变默认关联。
        let token = generation
        OpenWithResolver.describe(app) { [weak self] result in
            guard let self, self.generation == token,
                  let index = self.applications.firstIndex(where: { $0.url == app }) else { return }
            var updated = result
            updated.isDefault = self.applications[index].isDefault
            self.applications[index] = updated
            let item = self.appPopup.menu?.item(withTag: index)
            item?.title = updated.isDefault ? L("%@（默认）", updated.name) : updated.name
            item?.image = updated.icon
        }
    }

    private func name(of app: URL) -> String {
        applications.first { $0.url == app }?.name ?? app.deletingPathExtension().lastPathComponent
    }

    @objc private func changeAllPressed() {
        guard let window, window.isVisible, window.attachedSheet == nil,
              let appURL = currentlySelectedAppURL, let utType = currentUTType else { return }
        let appName = name(of: appURL)
        let token = generation
        let extLabel = currentExtension.isEmpty
            ? (utType.localizedDescription ?? utType.identifier)
            : ".\(currentExtension.uppercased())"
        let alert = NSAlert()
        alert.messageText = L("默认用「%@」打开 %@ 文件？", appName, extLabel)
        alert.informativeText = L("此更改将应用到这台 Mac 上的所有 %@ 文件。", extLabel)
        alert.beginConfirmation(for: window, action: L("全部更改")) { [weak self] confirmed in
            guard confirmed, self?.generation == token, self?.currentlySelectedAppURL == appURL, self?.currentUTType == utType else { return }
            self?.applyDefaultApplication(appURL, for: utType)
        }
    }

    func applyDefaultApplication(_ appURL: URL, for utType: UTType, completion: ((Error?) -> Void)? = nil) {
        let std = appURL.browsingDirectoryURL
        let appName = name(of: std)
        let token = generation
        changeAllButton.isEnabled = false
        defaultAppSetter(std, utType) { [weak self] error in
            DispatchQueue.main.async {
                guard let self, self.generation == token else { completion?(error); return }
                if let error {
                    self.openWithFeedbackLabel.textColor = .systemRed
                    self.openWithFeedbackLabel.stringValue = L("更改默认打开方式失败：%@", error.localizedDescription)
                    self.openWithFeedbackLabel.isHidden = false
                    self.syncOpenWithButtons()
                } else {
                    self.currentDefaultAppURL = std
                    var options = self.applications
                    for index in options.indices { options[index].isDefault = options[index].url == std }
                    if let index = options.firstIndex(where: \.isDefault) {
                        let chosen = options.remove(at: index)
                        options.insert(chosen, at: 0)
                    }
                    self.rebuildOpenWithMenu(candidates: options, selecting: self.currentlySelectedAppURL)
                    let extText = self.currentExtension.isEmpty ? L("此类文件") : ".\(self.currentExtension.uppercased())"
                    self.openWithFeedbackLabel.textColor = Theme.secondaryText
                    let result = L("%@ 默认使用「%@」打开", extText, appName)
                    self.openWithFeedbackLabel.stringValue = result
                    self.openWithFeedbackLabel.isHidden = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                        if self?.openWithFeedbackLabel.stringValue == result {
                            self?.openWithFeedbackLabel.isHidden = true
                        }
                    }
                }
                completion?(error)
            }
        }
    }

    @objc private func openWithSelectedPressed() {
        guard let appURL = currentlySelectedAppURL, !targetFileURLs.isEmpty else { return }
        let token = generation
        NSWorkspace.shared.open(targetFileURLs, withApplicationAt: appURL,
                                configuration: NSWorkspace.OpenConfiguration()) { [weak self] _, error in
            guard let error else { return }
            DispatchQueue.main.async {
                guard let self, self.generation == token else { return }
                self.openWithFeedbackLabel.textColor = .systemRed
                self.openWithFeedbackLabel.stringValue = L("无法打开：%@", error.localizedDescription)
                self.openWithFeedbackLabel.isHidden = false
            }
        }
    }

    @objc private func copyPathPressed() {
        browser?.copyPaths(revealURLs, fromInfo: true)
    }

    @objc private func revealPressed() {
        guard !revealURLs.isEmpty else { return }
        FinderReveal.show { [revealURLs] in revealURLs }
    }

    // MARK: - Test Hooks

    var isVisibleForTesting: Bool { window?.isVisible == true }
    var windowTitleForTesting: String { window?.title ?? "" }
    var summaryFieldsForTesting: [(label: String, value: String)] { recordedSummaryFields }
    var openWithTitlesForTesting: [String] { appPopup.itemTitles }
    var openWithAppURLsForTesting: [URL] { applications.map(\.url) }
    var canChangeAllDefaultAppForTesting: Bool { !openWithCard.isHidden && changeAllButton.isEnabled }
    var openWithSectionHiddenForTesting: Bool { openWithCard.isHidden }
    var targetUTTypeForTesting: UTType? { currentUTType }
    var feedbackTextForTesting: String { openWithFeedbackLabel.isHidden ? "" : openWithFeedbackLabel.stringValue }
    func requestDefaultChangeForTesting() -> NSWindow? {
        changeAllButton.performClick(nil)
        return window?.attachedSheet
    }
    var sizeButtonForTesting: NSButton? { sizeRequest?.button }
    var measuringForTesting: Bool { sizeOperation != nil }
    func closeForTesting() { window?.close() }
}
