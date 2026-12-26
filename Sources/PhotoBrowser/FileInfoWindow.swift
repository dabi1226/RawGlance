import AppKit
import ImageIO
import PhotoBrowserCore
import UniformTypeIdentifiers

/// LaunchServices「打开方式」查询与默认关联辅助器。
///
/// 优先按扩展名对应的 `UTType` 在本机内存查询默认应用与候选应用列表，避免在右键点击或打开简介窗口时
/// 对 SMB 网络卷上的文件发起同步 `stat` / `getxattr` 探测；修改默认打开方式统一走系统级 `UTType`
/// 关联（`NSWorkspace.setDefaultApplication(at:toOpen:)`），绝不向照片原文件或 NAS 目录写入 `._` 扩展属性。
enum OpenWithResolver {
    struct Candidate: Equatable {
        let url: URL
        let name: String
        let isDefault: Bool
    }

    struct Resolution {
        let contentType: UTType?
        let fileExtension: String
        let defaultAppURL: URL?
        let candidates: [Candidate]
    }

    static func contentType(forExtension ext: String) -> UTType? {
        let cleaned = ext.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleaned.isEmpty else { return nil }
        return UTType(filenameExtension: cleaned)
    }

    static func applicationName(for appURL: URL) -> String {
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

    static func applicationIcon(for appURL: URL, size: CGFloat = 16) -> NSImage {
        let icon = NSWorkspace.shared.icon(forFile: appURL.path)
        icon.size = NSSize(width: size, height: size)
        return icon
    }

    static func resolve(for fileURL: URL, overrideDefaultApp: URL? = nil) -> Resolution {
        let ext = fileURL.pathExtension
        let utType = contentType(forExtension: ext)
        let defaultURL: URL?
        if let overrideDefaultApp {
            defaultURL = overrideDefaultApp.standardizedFileURL
        } else if let utType, let byType = NSWorkspace.shared.urlForApplication(toOpen: utType) {
            defaultURL = byType.standardizedFileURL
        } else if ext.isEmpty {
            defaultURL = NSWorkspace.shared.urlForApplication(toOpen: fileURL)?.standardizedFileURL
        } else {
            defaultURL = nil
        }

        var rawApps: [URL] = []
        if let utType {
            rawApps = NSWorkspace.shared.urlsForApplications(toOpen: utType)
        }
        if rawApps.isEmpty, ext.isEmpty {
            rawApps = NSWorkspace.shared.urlsForApplications(toOpen: fileURL)
        }
        if let defaultURL, !rawApps.contains(where: { $0.standardizedFileURL == defaultURL }) {
            rawApps.insert(defaultURL, at: 0)
        }

        var seen = Set<String>()
        var others: [Candidate] = []
        var defaultCandidate: Candidate?

        for app in rawApps {
            let std = app.standardizedFileURL
            guard seen.insert(std.path).inserted else { continue }
            let name = applicationName(for: std)
            if let defaultURL, std == defaultURL {
                defaultCandidate = Candidate(url: std, name: name, isDefault: true)
            } else {
                others.append(Candidate(url: std, name: name, isDefault: false))
            }
        }
        others.sort {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        var all: [Candidate] = []
        if let defaultCandidate { all.append(defaultCandidate) }
        all.append(contentsOf: others)
        return Resolution(contentType: utType, fileExtension: ext, defaultAppURL: defaultURL, candidates: all)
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

/// 原生「简介」面板：支持单文件、文件夹、当前目录及多选项目汇总，并可修改某种文件格式的 macOS 默认打开方式。
@MainActor
final class FileInfoWindowController: NSObject, NSWindowDelegate {
    static let shared = FileInfoWindowController()

    /// 可在测试中替换，避免单元测试篡改用户本机真实的 LaunchServices 默认应用设置。
    var defaultAppSetter: (URL, UTType, @escaping @Sendable (Error?) -> Void) -> Void = { appURL, utType, completion in
        NSWorkspace.shared.setDefaultApplication(at: appURL, toOpen: utType, completion: completion)
    }

    private var window: FileInfoPanelWindow?
    private weak var browser: BrowserController?
    private var generation = 0

    // Header views
    private let previewImageView = NSImageView()
    private let titleLabel = NSTextField(wrappingLabelWithString: "")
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
    private var primaryPathForCopy: String = ""
    private var revealURLs: [URL] = []
    private var currentUTType: UTType?
    private var currentExtension: String = ""
    private var currentDefaultAppURL: URL?
    private var popupAppURLs: [URL] = []
    private var selectedAppIndex: Int = 0
    private var recordedSummaryFields: [(label: String, value: String)] = []
    private var dynamicValueFields: [String: NSTextField] = [:]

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

    func show(items: [MediaItem], directory: URL?, browser: BrowserController) {
        self.browser = browser
        ensureWindow()
        generation &+= 1
        let token = generation

        if items.isEmpty {
            if let directory {
                configureForDirectory(url: directory, knownListing: browser.session.items,
                                      volume: browser.session.volume, token: token)
            }
            return
        }
        if items.count == 1, let only = items.first {
            if only.isDirectory {
                let listing = (browser.session.directory?.standardizedFileURL == only.url.standardizedFileURL)
                    ? browser.session.items : nil
                configureForDirectory(url: only.url, item: only, knownListing: listing,
                                      volume: browser.session.volume, token: token)
            } else {
                configureForSingleFile(only, volume: browser.session.volume, token: token)
            }
        } else {
            configureForMultipleItems(items, directory: directory, volume: browser.session.volume, token: token)
        }
        presentWindow()
    }

    func showCurrentDirectory(_ directory: URL, items: [MediaItem], volume: VolumeKind, browser: BrowserController) {
        self.browser = browser
        ensureWindow()
        generation &+= 1
        configureForDirectory(url: directory, knownListing: items, volume: volume, token: generation)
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
                      L("包含"), L("总大小"), L("时间范围"), L("媒体信息"), L("规格"), L("帧尺寸"),
                      L("时长"), L("尺寸"), L("相机"), L("镜头"), L("曝光"), L("色彩空间"), L("拍摄时间")]
        let width = labels.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        return min(116, max(66, ceil(width) + 5))
    }()

    @discardableResult
    private func addKeyValueRow(to stack: NSStackView, label: String, value: String, record: Bool = true) -> NSTextField {
        if record {
            recordedSummaryFields.append((label: label, value: value))
        }
        let keyField = NSTextField(wrappingLabelWithString: label)
        keyField.font = .systemFont(ofSize: 11.5, weight: .medium)
        keyField.textColor = Theme.secondaryText
        keyField.alignment = .right
        keyField.translatesAutoresizingMaskIntoConstraints = false
        keyField.widthAnchor.constraint(equalToConstant: Self.keyColumnWidth).isActive = true

        let valueField = NSTextField(wrappingLabelWithString: value)
        valueField.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        valueField.textColor = Theme.primaryText
        valueField.isSelectable = true
        valueField.lineBreakMode = .byCharWrapping
        valueField.translatesAutoresizingMaskIntoConstraints = false
        valueField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let row = NSStackView(views: [keyField, valueField])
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

    private static func formattedByteSize(_ bytes: Int64) -> String {
        let human = byteFormatter.string(fromByteCount: bytes)
        let exact = exactNumberFormatter.string(from: NSNumber(value: bytes)) ?? "\(bytes)"
        return bytes == 1 ? L("%@（1 字节）", human) : L("%@（%@ 字节）", human, exact)
    }

    /// 已知清单和后台读取的目录采用相同的统计范围与单复数规则。
    private static func folderSummary(_ entries: [MediaItem]) -> (subtitle: String, size: String) {
        let files = entries.filter { !$0.isDirectory }
        let folders = entries.count - files.count
        let total = files.reduce(Int64(0)) { $0 + $1.size }
        let fileText = files.count == 1 ? L("1 个文件") : L("%@ 个文件", String(files.count))
        let folderText = folders == 1 ? L("1 个子文件夹") : L("%@ 个子文件夹", String(folders))
        let breakdown = folders > 0 ? L("%@、%@", fileText, folderText) : fileText
        let subtitle = entries.count == 1 ? L("文件夹 · 1 项") : L("文件夹 · %@ 项", String(entries.count))
        return (subtitle, L("%@（当前层 %@）", formattedByteSize(total), breakdown))
    }

    // MARK: - Configurations

    private func resetCommonState() {
        recordedSummaryFields.removeAll()
        dynamicValueFields.removeAll()
        clearStack(generalRowsStack)
        clearStack(mediaSpecsRowsStack)
        openWithFeedbackLabel.stringValue = ""
        openWithFeedbackLabel.isHidden = true
    }

    private func configureForSingleFile(_ item: MediaItem, volume: VolumeKind, token: Int) {
        resetCommonState()
        window?.title = L("%@ 简介", item.name)
        targetFileURLs = [item.url]
        primaryPathForCopy = item.url.path
        revealURLs = [item.url]

        let kindText = OpenWithResolver.localizedKindDescription(for: item)
        titleLabel.stringValue = item.name
        subtitleLabel.stringValue = "\(item.kind.localizedName) · \(Self.byteFormatter.string(fromByteCount: item.size))"
        applyPreviewIcon(for: item, token: token)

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
        configureOpenWith(representativeURL: item.url, overrideDefault: nil)
    }

    private func configureForDirectory(url: URL, item: MediaItem? = nil,
                                       knownListing: [MediaItem]?, volume: VolumeKind, token: Int) {
        resetCommonState()
        let folderURL = url.standardizedFileURL
        let name = item?.name ?? (folderURL.lastPathComponent.isEmpty ? folderURL.path : folderURL.lastPathComponent)
        window?.title = L("%@ 简介", name)
        targetFileURLs = []
        primaryPathForCopy = folderURL.path
        revealURLs = [folderURL]

        previewImageView.image = NSImage(systemSymbolName: "folder.fill", accessibilityDescription: L("文件夹"))?
            .withSymbolConfiguration(.init(pointSize: 40, weight: .regular))
        previewImageView.contentTintColor = Theme.accent
        titleLabel.stringValue = name

        let sizePlaceholder: String
        if let knownListing {
            let summary = Self.folderSummary(knownListing)
            sizePlaceholder = summary.size
            subtitleLabel.stringValue = summary.subtitle
        } else {
            sizePlaceholder = L("正在统计直属项目…")
            subtitleLabel.stringValue = L("文件夹")
        }

        addKeyValueRow(to: generalRowsStack, label: L("种类"), value: L("文件夹"))
        addKeyValueRow(to: generalRowsStack, label: L("大小"), value: sizePlaceholder)
        addKeyValueRow(to: generalRowsStack, label: L("位置"), value: folderURL.deletingLastPathComponent().path)
        if let item {
            addKeyValueRow(to: generalRowsStack, label: L("创建时间"), value: Self.dateFormatter.string(from: item.created))
            addKeyValueRow(to: generalRowsStack, label: L("修改时间"), value: Self.dateFormatter.string(from: item.modified))
        }
        addKeyValueRow(to: generalRowsStack, label: L("存储卷"), value: volume == .network ? L("网络共享卷") : L("本地磁盘"))

        mediaSpecsCard.isHidden = true
        openWithCard.isHidden = true

        probeVolumeDetailsAsync(for: folderURL, fallbackVolume: volume, token: token)
        if knownListing == nil {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let scanned = try? MediaEnumerator.scan(folderURL)
                DispatchQueue.main.async {
                    guard let self, self.generation == token else { return }
                    guard let entries = scanned else {
                        self.updateRecordedField(label: L("大小"), value: L("无法读取目录内容"))
                        return
                    }
                    let summary = Self.folderSummary(entries)
                    self.subtitleLabel.stringValue = summary.subtitle
                    self.updateRecordedField(label: L("大小"), value: summary.size)
                }
            }
        }
    }

    private func configureForMultipleItems(_ items: [MediaItem], directory: URL?,
                                           volume: VolumeKind, token: Int) {
        resetCommonState()
        window?.title = L("%@ 个项目 简介", String(items.count))
        let files = items.filter { !$0.isDirectory }
        let folders = items.count - files.count
        targetFileURLs = files.map(\.url)
        revealURLs = items.map(\.url)
        let parentPath = (directory ?? items.first?.url.deletingLastPathComponent())?.standardizedFileURL.path ?? ""
        primaryPathForCopy = items.map(\.url.path).joined(separator: "\n")

        previewImageView.image = NSImage(systemSymbolName: "square.stack.3d.up.fill",
                                         accessibilityDescription: L("多个项目"))?
            .withSymbolConfiguration(.init(pointSize: 38, weight: .regular))
        previewImageView.contentTintColor = Theme.accent

        let totalBytes = files.reduce(Int64(0)) { $0 + $1.size }
        titleLabel.stringValue = L("已选 %@ 个项目", String(items.count))
        subtitleLabel.stringValue = L("共 %@", Self.byteFormatter.string(fromByteCount: totalBytes))

        var parts: [String] = []
        let imageCount = files.filter { $0.kind == .image }.count
        let rawCount = files.filter { $0.kind == .raw }.count
        let videoCount = files.filter { $0.kind == .video }.count
        let audioCount = files.filter { $0.kind == .audio }.count
        let otherCount = files.filter { $0.kind == .other }.count
        if imageCount > 0 { parts.append(imageCount == 1 ? L("1 张图片") : L("%@ 张图片", String(imageCount))) }
        if rawCount > 0 { parts.append(rawCount == 1 ? L("1 张 RAW") : L("%@ 张 RAW", String(rawCount))) }
        if videoCount > 0 { parts.append(videoCount == 1 ? L("1 个视频") : L("%@ 个视频", String(videoCount))) }
        if audioCount > 0 { parts.append(audioCount == 1 ? L("1 个音频") : L("%@ 个音频", String(audioCount))) }
        if otherCount > 0 { parts.append(otherCount == 1 ? L("1 个其他文件") : L("%@ 个其他文件", String(otherCount))) }
        if folders > 0 { parts.append(folders == 1 ? L("1 个文件夹") : L("%@ 个文件夹", String(folders))) }

        addKeyValueRow(to: generalRowsStack, label: L("包含"), value: parts.joined(separator: " · "))
        let size = Self.formattedByteSize(totalBytes)
        addKeyValueRow(to: generalRowsStack, label: L("总大小"),
                       value: folders > 0 ? L("%@（不含所选子文件夹内部大小）", size) : size)
        if !parentPath.isEmpty {
            addKeyValueRow(to: generalRowsStack, label: L("位置"), value: parentPath)
        }
        if let earliest = items.map(\.created).min(), let latest = items.map(\.modified).max() {
            addKeyValueRow(to: generalRowsStack, label: L("时间范围"),
                           value: L("%@ 至\n%@", Self.dateFormatter.string(from: earliest), Self.dateFormatter.string(from: latest)))
        }
        addKeyValueRow(to: generalRowsStack, label: L("存储卷"), value: volume == .network ? L("网络共享卷") : L("本地磁盘"))
        if let firstURL = items.first?.url {
            probeVolumeDetailsAsync(for: firstURL, fallbackVolume: volume, token: token)
        }

        mediaSpecsCard.isHidden = true

        // 如果多选项全部是同一种扩展名的非目录文件（例如框选了一批 .CR3 或 .ARW），照常开放默认打开方式设置。
        let distinctExts = Set(files.map { $0.url.pathExtension.lowercased() }.filter { !$0.isEmpty })
        if folders == 0, !files.isEmpty, distinctExts.count == 1, let sample = files.first {
            openWithCard.isHidden = false
            configureOpenWith(representativeURL: sample.url, overrideDefault: nil)
        } else {
            openWithCard.isHidden = true
        }
    }

    // MARK: - Preview, Volume & Media Specs (Zero Main-Thread I/O)

    private func applyPreviewIcon(for item: MediaItem, token: Int) {
        previewImageView.contentTintColor = nil
        let version = (size: item.size, modified: item.modifiedInterval)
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
        let url = item.url
        let isVideo = (item.kind == .video)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let cgImage: CGImage?
            if isVideo {
                cgImage = try? VideoPosterStore.shared.poster(for: url, maxPixelSize: 256, stamp: version).image
            } else {
                cgImage = (try? ThumbnailDecoder.decodeQuickly(url: url, maxPixelSize: 256, knownFileSize: version.size)?.image)
                    ?? (try? ThumbnailDecoder.decode(url: url, maxPixelSize: 256, knownFileSize: version.size).image)
            }
            guard let cgImage else { return }
            DispatchQueue.main.async {
                guard let self, self.generation == token else { return }
                self.previewImageView.contentTintColor = nil
                self.previewImageView.image = NSImage(cgImage: cgImage, size: NSSize(width: 56, height: 56))
            }
        }
    }

    private func probeVolumeDetailsAsync(for url: URL, fallbackVolume: VolumeKind, token: Int) {
        let fallbackIsLocal = (fallbackVolume == .local)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let keys: Set<URLResourceKey> = [
                .volumeNameKey, .volumeLocalizedFormatDescriptionKey,
                .volumeIsLocalKey, .volumeIsReadOnlyKey, .isWritableKey
            ]
            guard let values = try? url.resourceValues(forKeys: keys) else { return }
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
    }

    private func populateMediaSpecsAsync(for item: MediaItem, token: Int) {
        let stamp = (size: item.size, modified: item.modifiedInterval)
        if item.kind == .video {
            if let info = VideoPosterStore.shared.cachedInfo(for: item.url, stamp: stamp) {
                renderVideoSpecs(info)
            } else {
                addKeyValueRow(to: mediaSpecsRowsStack, label: L("媒体信息"), value: L("正在读取…"), record: false)
                VideoPosterStore.shared.info(for: item.url, stamp: stamp) { [weak self] info in
                    guard let self, self.generation == token else { return }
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
            MetadataStore.shared.request(for: item.url, stamp: stamp) { [weak self] result in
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

    private func configureOpenWith(representativeURL: URL, overrideDefault: URL?) {
        let resolution = OpenWithResolver.resolve(for: representativeURL, overrideDefaultApp: overrideDefault)
        currentUTType = resolution.contentType
        currentExtension = resolution.fileExtension
        currentDefaultAppURL = resolution.defaultAppURL

        rebuildOpenWithMenu(candidates: resolution.candidates, selecting: resolution.defaultAppURL)
    }

    private func rebuildOpenWithMenu(candidates: [OpenWithResolver.Candidate], selecting preferredURL: URL?) {
        appPopup.removeAllItems()
        popupAppURLs.removeAll()

        let menu = NSMenu()
        for (index, candidate) in candidates.enumerated() {
            let title = candidate.isDefault ? L("%@（默认）", candidate.name) : candidate.name
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.image = OpenWithResolver.applicationIcon(for: candidate.url)
            item.tag = index
            menu.addItem(item)
            popupAppURLs.append(candidate.url)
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
           let idx = popupAppURLs.firstIndex(where: { $0.standardizedFileURL == preferredURL.standardizedFileURL }) {
            selectedAppIndex = idx
            appPopup.selectItem(withTag: idx)
        } else if !popupAppURLs.isEmpty {
            selectedAppIndex = 0
            appPopup.selectItem(withTag: 0)
        } else {
            selectedAppIndex = -1
        }
        syncOpenWithButtons()
    }

    private var currentlySelectedAppURL: URL? {
        guard popupAppURLs.indices.contains(selectedAppIndex) else { return nil }
        return popupAppURLs[selectedAppIndex]
    }

    private func syncOpenWithButtons() {
        let selected = currentlySelectedAppURL?.standardizedFileURL
        openNowButton.isEnabled = (selected != nil && !targetFileURLs.isEmpty)
        if let selected, let currentUTType, !currentUTType.isDynamic {
            changeAllButton.isEnabled = (selected != currentDefaultAppURL?.standardizedFileURL)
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
        guard popupAppURLs.indices.contains(item.tag) else { return }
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
        let handleSelection: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .OK, let picked = panel.url?.standardizedFileURL else { return }
            self.selectOrInsertCustomApplication(picked)
        }
        if let window {
            panel.beginSheetModal(for: window, completionHandler: handleSelection)
        } else {
            panel.begin(completionHandler: handleSelection)
        }
    }

    func selectOrInsertCustomApplication(_ appURL: URL) {
        let std = appURL.standardizedFileURL
        if let existing = popupAppURLs.firstIndex(where: { $0.standardizedFileURL == std }) {
            selectedAppIndex = existing
            appPopup.selectItem(withTag: existing)
            syncOpenWithButtons()
            return
        }
        var rebuilt: [OpenWithResolver.Candidate] = popupAppURLs.map { url in
            OpenWithResolver.Candidate(
                url: url,
                name: OpenWithResolver.applicationName(for: url),
                isDefault: url.standardizedFileURL == currentDefaultAppURL?.standardizedFileURL
            )
        }
        rebuilt.append(OpenWithResolver.Candidate(
            url: std,
            name: OpenWithResolver.applicationName(for: std),
            isDefault: std == currentDefaultAppURL?.standardizedFileURL
        ))
        rebuildOpenWithMenu(candidates: rebuilt, selecting: std)
    }

    @objc private func changeAllPressed() {
        guard let appURL = currentlySelectedAppURL, let utType = currentUTType else { return }
        let appName = OpenWithResolver.applicationName(for: appURL)
        let extLabel = currentExtension.isEmpty
            ? (utType.localizedDescription ?? utType.identifier)
            : ".\(currentExtension.uppercased())"
        let alert = NSAlert()
        alert.messageText = L("默认用「%@」打开 %@ 文件？", appName, extLabel)
        alert.informativeText = L("此更改将应用到这台 Mac 上的所有 %@ 文件。", extLabel)
        alert.addButton(withTitle: L("全部更改"))
        alert.addButton(withTitle: L("取消"))
        if let window {
            alert.beginSheetModal(for: window) { [weak self] response in
                guard response == .alertFirstButtonReturn else { return }
                self?.applyDefaultApplication(appURL, for: utType)
            }
        } else {
            applyDefaultApplication(appURL, for: utType)
        }
    }

    func applyDefaultApplication(_ appURL: URL, for utType: UTType, completion: ((Error?) -> Void)? = nil) {
        let std = appURL.standardizedFileURL
        let appName = OpenWithResolver.applicationName(for: std)
        changeAllButton.isEnabled = false
        defaultAppSetter(std, utType) { [weak self] error in
            DispatchQueue.main.async {
                guard let self else { completion?(error); return }
                if let error {
                    self.openWithFeedbackLabel.textColor = .systemRed
                    self.openWithFeedbackLabel.stringValue = L("更改默认打开方式失败：%@", error.localizedDescription)
                    self.openWithFeedbackLabel.isHidden = false
                    self.syncOpenWithButtons()
                } else {
                    self.currentDefaultAppURL = std
                    if let sample = self.targetFileURLs.first {
                        self.configureOpenWith(representativeURL: sample, overrideDefault: std)
                    }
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
        NSWorkspace.shared.open(targetFileURLs, withApplicationAt: appURL,
                                configuration: NSWorkspace.OpenConfiguration()) { [weak self] _, error in
            guard let error else { return }
            DispatchQueue.main.async {
                self?.openWithFeedbackLabel.textColor = .systemRed
                self?.openWithFeedbackLabel.stringValue = L("无法打开：%@", error.localizedDescription)
                self?.openWithFeedbackLabel.isHidden = false
            }
        }
    }

    @objc private func copyPathPressed() {
        guard !primaryPathForCopy.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(primaryPathForCopy, forType: .string)
        browser?.reportStatusFromAuxiliaryWindow(L("已复制路径"))
    }

    @objc private func revealPressed() {
        guard !revealURLs.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(revealURLs)
    }

    // MARK: - Test Hooks

    var isVisibleForTesting: Bool { window?.isVisible == true }
    var windowTitleForTesting: String { window?.title ?? "" }
    var summaryFieldsForTesting: [(label: String, value: String)] { recordedSummaryFields }
    var openWithTitlesForTesting: [String] { appPopup.itemTitles }
    var openWithAppURLsForTesting: [URL] { popupAppURLs }
    var canChangeAllDefaultAppForTesting: Bool { !openWithCard.isHidden && changeAllButton.isEnabled }
    var openWithSectionHiddenForTesting: Bool { openWithCard.isHidden }
    var targetUTTypeForTesting: UTType? { currentUTType }
    var feedbackTextForTesting: String { openWithFeedbackLabel.isHidden ? "" : openWithFeedbackLabel.stringValue }
    func closeForTesting() { window?.orderOut(nil) }
}
