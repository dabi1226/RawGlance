import AppKit
import PhotoBrowserCore

/// The EXIFTool panel: every tag the tool reports, grouped and translated, plus the literal
/// `exiftool -G -s` dump for anyone who wants the raw truth.
///
/// Extraction always happens on a worker queue (`MetadataStore`), results come back on the
/// main queue, and a late answer for a photo the user already left is dropped.
///
/// Layout notes, because this panel is the narrowest surface in the window:
/// * its content starts below the titlebar/toolbar (`safeAreaLayoutGuide`), so the transparent
///   toolbar never covers the file's name — the sidebar gets that inset from AppKit, a custom
///   view has to ask for it;
/// * one row is one fact: the Chinese label and the raw exiftool name on the left, the value in
///   its own right-aligned column that can never collide with the label, however long either is;
/// * row heights are measured from the value's wrapped text instead of guessed, so a long path
///   wraps into a taller row instead of being clipped or pushing its neighbours around.
/// GPU 直出的预览画布：直接把 `CGImage` 交给 `CALayer.contents` 由 WindowServer 硬件缩放，
/// 避免 `NSImageView` 在 `CA::Transaction::commit` 时走 CPU `vImage` 16 位浮点色彩转换。
private final class InspectorPreviewCanvas: NSView {
    private let imageLayer = CALayer()
    private(set) var currentImage: CGImage?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        imageLayer.contentsGravity = .resizeAspect
        imageLayer.minificationFilter = .linear
        imageLayer.magnificationFilter = .linear
        layer?.addSublayer(imageLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.frame = bounds
        CATransaction.commit()
    }

    func setCGImage(_ cgImage: CGImage?) {
        currentImage = cgImage
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = cgImage
        imageLayer.frame = bounds
        CATransaction.commit()
    }
}

final class InspectorView: AppearanceAwareView {
    static let preferredWidth: CGFloat = 322

    /// 参照访达右侧预览栏：顶部直接显示选中文件的高清缩略图，下方保留完整可过滤的 EXIFTool 元数据。
    var previewImageProvider: ((MediaItem) -> CGImage?)?
    private let previewContainer = NSView()
    private let previewCanvas = InspectorPreviewCanvas()
    private let previewDecodeQueue = DispatchQueue(label: "PhotoBrowser.inspectorPreview", qos: .userInitiated)
    private let titleLabel = Theme.label("元数据", size: 13, weight: .semibold, color: Theme.primaryText)
    private let subtitleLabel = Theme.label("", size: 11)
    private let statusLabel = Theme.label("", size: 10, color: NSColor.tertiaryLabelColor)
    private let commandLabel = Theme.label("", size: 10, color: NSColor.tertiaryLabelColor)
    private let modeControl = NSSegmentedControl(labels: ["分组", "原始"], trackingMode: .selectOne, target: nil, action: nil)
    private let searchField = NSSearchField()
    private let header = NSStackView()
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let rawTextView = NSTextView()
    private let rawScroll = NSScrollView()
    private let spinner = NSProgressIndicator()
    private let copyButton = NSButton()
    private let revealButton = NSButton()
    private var rows: [InspectorRow] = []
    private var rowHeights: [CGFloat] = []
    private var metadata: ExifMetadata?
    private var rawDump: String?
    private var currentURL: URL?
    private var currentItem: MediaItem?
    private var loadedStamp: (size: Int64, modified: TimeInterval)?
    private var requestToken = 0
    /// Width the current row heights were measured at; a resize re-measures them.
    private var measuredWidth: CGFloat = 0
    private var isReloading = false
    private var isSlideAnimating = false
    private var isCollapsingSlide = false
    private var slideAnimationDeadline: CFTimeInterval = 0
    private var pendingDeferredApply: (token: Int, result: Result<ExifMetadata, Error>, item: MediaItem)?
    private(set) var tableReloadCountForTesting = 0

    private var isCurrentlySliding: Bool {
        isSlideAnimating && CACurrentMediaTime() < slideAnimationDeadline
    }

    private enum InspectorRow {
        case section(title: String, symbol: String)
        case row(MetadataRow)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        fillColor = Theme.chrome
        build()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: - Construction

    private func build() {
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 2
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        commandLabel.lineBreakMode = .byTruncatingMiddle
        statusLabel.lineBreakMode = .byTruncatingTail

        previewContainer.translatesAutoresizingMaskIntoConstraints = false
        previewContainer.wantsLayer = true
        previewContainer.layer?.cornerRadius = 8
        previewContainer.layer?.masksToBounds = true
        previewContainer.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.04).cgColor
        previewContainer.isHidden = true

        previewCanvas.translatesAutoresizingMaskIntoConstraints = false
        previewCanvas.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        previewCanvas.setContentCompressionResistancePriority(.init(1), for: .vertical)
        previewCanvas.setContentHuggingPriority(.init(1), for: .horizontal)
        previewContainer.addSubview(previewCanvas)
        NSLayoutConstraint.activate([
            previewContainer.heightAnchor.constraint(equalToConstant: 152),
            previewCanvas.topAnchor.constraint(equalTo: previewContainer.topAnchor, constant: 6),
            previewCanvas.bottomAnchor.constraint(equalTo: previewContainer.bottomAnchor, constant: -6),
            previewCanvas.leadingAnchor.constraint(equalTo: previewContainer.leadingAnchor, constant: 6),
            previewCanvas.trailingAnchor.constraint(equalTo: previewContainer.trailingAnchor, constant: -6)
        ])

        // The identity block: preview card on top (like Finder's right preview pane) + file summary.
        header.setViews([previewContainer, titleLabel, subtitleLabel, statusLabel, commandLabel], in: .leading)
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = 4
        header.detachesHiddenViews = true
        header.translatesAutoresizingMaskIntoConstraints = false
        previewContainer.trailingAnchor.constraint(equalTo: header.trailingAnchor).isActive = true

        modeControl.selectedSegment = 0
        modeControl.segmentStyle = .rounded
        // 选中段用系统默认配色（强调色）：以前压成中性灰，整个面板看着没上色。
        modeControl.role = .tabs
        modeControl.controlSize = .small
        modeControl.translatesAutoresizingMaskIntoConstraints = false
        modeControl.target = self
        modeControl.action = #selector(modeChanged)

        copyButton.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "复制")
        copyButton.bezelStyle = .texturedRounded
        copyButton.isBordered = false
        copyButton.toolTip = "复制当前显示的元数据"
        copyButton.target = self
        copyButton.action = #selector(copyAll)
        revealButton.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "重新读取")
        revealButton.bezelStyle = .texturedRounded
        revealButton.isBordered = false
        revealButton.toolTip = "重新运行 exiftool"
        revealButton.target = self
        revealButton.action = #selector(reloadMetadata)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false

        // 分组 / 原始 on the left, the two icon buttons on the right: the row says "this is how the
        // panel reads, and these are the two things you can do to it".
        let controls = NSStackView(views: [modeControl, NSView(), spinner, copyButton, revealButton])
        controls.orientation = .horizontal
        controls.spacing = 6
        controls.translatesAutoresizingMaskIntoConstraints = false
        controls.setHuggingPriority(.defaultLow, for: .horizontal)

        searchField.placeholderString = "过滤标签或值"
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.target = self
        searchField.action = #selector(searchChanged)
        searchField.sendsSearchStringImmediately = true
        searchField.controlSize = .small

        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("main")))
        table.headerView = nil
        table.dataSource = self
        table.delegate = self
        table.rowHeight = 34
        table.backgroundColor = Theme.chrome
        table.gridStyleMask = []
        table.selectionHighlightStyle = .none
        table.usesAutomaticRowHeights = false
        table.style = .plain
        table.intercellSpacing = NSSize(width: 0, height: 0)
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = true
        scroll.backgroundColor = Theme.chrome
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        scroll.translatesAutoresizingMaskIntoConstraints = false

        rawTextView.isEditable = false
        rawTextView.isRichText = false
        rawTextView.drawsBackground = true
        rawTextView.backgroundColor = Theme.chrome
        rawTextView.textColor = Theme.primaryText
        rawTextView.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        rawTextView.textContainerInset = NSSize(width: 8, height: 8)
        rawScroll.documentView = rawTextView
        rawScroll.hasVerticalScroller = true
        rawScroll.drawsBackground = true
        rawScroll.backgroundColor = Theme.chrome
        rawScroll.automaticallyAdjustsContentInsets = false
        rawScroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        rawScroll.translatesAutoresizingMaskIntoConstraints = false
        rawScroll.isHidden = true

        let separator = Theme.separatorLine()
        addSubview(header)
        addSubview(controls)
        addSubview(separator)
        addSubview(searchField)
        addSubview(scroll)
        addSubview(rawScroll)

        NSLayoutConstraint.activate([
            // 透明工具栏盖在内容上：面板的第一行必须从安全区以下开始，否则标题被工具栏挡住。
            // 全屏时安全区自动变成 0，面板照样贴到顶。
            header.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 12),
            header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            header.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            controls.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 10),
            controls.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            controls.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            controls.heightAnchor.constraint(equalToConstant: 20),
            separator.topAnchor.constraint(equalTo: controls.bottomAnchor, constant: 10),
            separator.leadingAnchor.constraint(equalTo: leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            separator.heightAnchor.constraint(equalToConstant: 1),
            searchField.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 10),
            searchField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            searchField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            scroll.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            rawScroll.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 8),
            rawScroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            rawScroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            rawScroll.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        showPlaceholder()
    }

    /// 侧栏过渡动画期间冻结内部表格宽度重测与晚到刷新，动画落定后再一次性补齐。
    func setSlideAnimating(_ animating: Bool, collapsing: Bool, duration: TimeInterval = 0.20) {
        isSlideAnimating = animating
        isCollapsingSlide = animating && collapsing
        if animating {
            slideAnimationDeadline = CACurrentMediaTime() + duration
            let scheduledDeadline = slideAnimationDeadline
            DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
                guard let self, self.isSlideAnimating,
                      abs(self.slideAnimationDeadline - scheduledDeadline) < 0.001 else { return }
                self.setSlideAnimating(false, collapsing: false)
            }
        } else {
            slideAnimationDeadline = 0
            if let pending = pendingDeferredApply {
                pendingDeferredApply = nil
                if pending.token == requestToken {
                    apply(pending.result, item: pending.item)
                }
            } else if window != nil, bounds.width >= 160, table.bounds.width >= 160,
                      abs(table.bounds.width - measuredWidth) > 0.5 {
                needsLayout = true
            }
        }
    }

    private func reloadTable(measuringAt width: CGFloat? = nil) {
        let targetWidth = max(160, (width ?? table.bounds.width) > 1 ? (width ?? table.bounds.width) : Self.preferredWidth)
        measuredWidth = targetWidth
        recomputeRowHeights(for: targetWidth)
        isReloading = true
        tableReloadCountForTesting += 1
        table.reloadData()
        isReloading = false
    }

    private func recomputeRowHeights(for width: CGFloat) {
        let safeWidth = max(160, width)
        rowHeights = rows.map { row in
            switch row {
            case .section: return 30
            case .row(let metadataRow): return InspectorTagCell.height(for: metadataRow, width: safeWidth)
            }
        }
    }

    /// Row heights depend on the panel's width: dragging the divider updates only changed row heights
    /// in place without destroying cells, and never runs mid-slide while opening or closing.
    override func layout() {
        super.layout()
        guard !isCurrentlySliding, !isCollapsingSlide else { return }
        let width = table.bounds.width
        guard width >= 160, !isReloading, !rows.isEmpty, abs(width - measuredWidth) > 0.5 else { return }
        measuredWidth = width
        let oldHeights = rowHeights
        recomputeRowHeights(for: width)
        isReloading = true
        var changed = IndexSet()
        for idx in rowHeights.indices where idx >= oldHeights.count || abs(rowHeights[idx] - oldHeights[idx]) > 0.5 {
            changed.insert(idx)
        }
        table.enumerateAvailableRowViews { rowView, row in
            guard row >= 0, row < self.rows.count,
                  case .row(let metaRow) = self.rows[row],
                  let cell = rowView.view(atColumn: 0) as? InspectorTagCell else { return }
            cell.updateLayoutWidth(width, row: metaRow)
        }
        if !changed.isEmpty {
            table.noteHeightOfRows(withIndexesChanged: changed)
        }
        isReloading = false
    }

    // MARK: - Content

    private func showPlaceholder() {
        loadedStamp = nil
        pendingDeferredApply = nil
        previewCanvas.setCGImage(nil)
        previewContainer.isHidden = true
        rows = [.section(title: "尚未选择文件", symbol: "info.circle")]
        reloadTable()
        titleLabel.stringValue = "元数据"
        subtitleLabel.stringValue = MetadataStore.shared.isAvailable ? "选中文件后自动读取" : "未安装 exiftool"
        statusLabel.stringValue = ""
        commandLabel.stringValue = MetadataStore.shared.isAvailable ? "" : "brew install exiftool"
        spinner.stopAnimation(nil)
    }

    /// Shows what can be shown synchronously, then asks EXIFTool in the background.
    func show(item: MediaItem?) {
        // 反复开关右侧栏查看同一张未改动照片时直接 0ms 复用现有表格与预览图，不清空重建 200+ 行标签。
        if let item, !item.isDirectory,
           currentURL == item.url,
           let loadedStamp,
           loadedStamp.size == item.size,
           loadedStamp.modified == item.modifiedInterval,
           metadata != nil {
            currentItem = item
            return
        }
        let changingFile = currentURL != item?.url
        requestToken += 1
        let token = requestToken
        pendingDeferredApply = nil
        rawTextView.string = ""
        metadata = nil
        loadedStamp = nil
        rawDump = nil
        currentItem = item
        guard let item else { currentURL = nil; showPlaceholder(); return }
        if item.isDirectory {
            currentURL = nil
            previewCanvas.setCGImage(nil)
            previewContainer.isHidden = true
            titleLabel.stringValue = item.name
            subtitleLabel.stringValue = "文件夹 · 双击打开"
            statusLabel.stringValue = ""
            commandLabel.stringValue = item.url.deletingLastPathComponent().path
            rows = [.section(title: "双击文件夹，查看其中的照片和子目录", symbol: "folder")]
            reloadTable()
            spinner.stopAnimation(nil)
            return
        }
        currentURL = item.url
        rawDump = nil
        if changingFile {
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
            rawScroll.contentView.scroll(to: .zero)
            rawScroll.reflectScrolledClipView(rawScroll.contentView)
        }
        updatePreviewThumbnail(for: item, token: token)
        titleLabel.stringValue = item.name
        titleLabel.toolTip = item.name
        subtitleLabel.stringValue = Self.subtitle(for: item)
        commandLabel.stringValue = item.url.deletingLastPathComponent().path
        commandLabel.toolTip = item.url.path
        metadata = nil
        let stamp = (size: item.size, modified: item.modifiedInterval)
        if let cached = MetadataStore.shared.cached(for: item.url, stamp: stamp) {
            apply(cached, item: item)
            return
        }
        rows = [.section(title: "正在运行 exiftool…", symbol: "hourglass")]
        statusLabel.stringValue = "正在读取元数据…"
        reloadTable()
        spinner.startAnimation(nil)
        MetadataStore.shared.request(for: item.url, stamp: stamp) { [weak self] result in
            guard let self, token == self.requestToken else { return }
            if self.isCurrentlySliding {
                self.pendingDeferredApply = (token: token, result: result, item: item)
                return
            }
            self.apply(result, item: item)
        }
    }

    /// `MP4 视频 · 990.9 MB · 8:42`, the line under the file's name.
    private static func subtitle(for item: MediaItem) -> String {
        var parts = [item.kind.localizedName]
        parts.append(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
        if item.kind == .video, !item.isNativelyPlayableVideo {
            parts.append("系统无法播放")
        } else if item.kind == .video,
                  let info = VideoPosterStore.shared.cachedInfo(for: item.url,
                                                                stamp: (item.size, item.modifiedInterval)),
                  info.hasDuration {
            parts.append(info.durationText)
        }
        return parts.joined(separator: " · ")
    }

    private func apply(_ result: Result<ExifMetadata, Error>, item: MediaItem) {
        spinner.stopAnimation(nil)
        subtitleLabel.stringValue = Self.subtitle(for: item)
        switch result {
        case .success(let metadata):
            self.metadata = metadata
            self.loadedStamp = (size: item.size, modified: item.modifiedInterval)
            statusLabel.stringValue = "exiftool \(metadata.version ?? "") · \(metadata.tags.count) 个标签"
            rebuildRows()
        case .failure(let error):
            metadata = nil
            loadedStamp = nil
            rows = [.section(title: ExifTool.describe(error), symbol: "exclamationmark.triangle")]
            statusLabel.stringValue = "读取失败"
            reloadTable()
        }
    }

    private func rebuildRows() {
        guard let metadata else { return }
        let needle = searchField.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        rows = []
        for section in MetadataPresenter.sections(for: metadata) {
            let matching = needle.isEmpty ? section.rows : section.rows.filter {
                $0.label.lowercased().contains(needle) || $0.tagName.lowercased().contains(needle)
                    || $0.value.lowercased().contains(needle)
            }
            guard !matching.isEmpty else { continue }
            rows.append(.section(title: section.title, symbol: section.symbol))
            rows.append(contentsOf: matching.map { .row($0) })
        }
        if rows.isEmpty {
            rows = [.section(title: needle.isEmpty ? "没有可显示的标签" : "没有匹配的标签", symbol: "magnifyingglass")]
        }
        // Precompute all row heights once at the target width (falling back to preferredWidth before expand).
        reloadTable()
    }

    private func updatePreviewThumbnail(for item: MediaItem, token: Int) {
        guard item.kind.hasPoster else {
            previewCanvas.setCGImage(nil)
            previewContainer.isHidden = true
            return
        }
        let version = (size: item.size, modified: item.modifiedInterval)
        if let hit = previewImageProvider?(item)
            ?? ThumbnailMemoryStore.shared.preview(url: item.url, version: version, edge: 256)?.image {
            previewCanvas.setCGImage(hit)
            previewContainer.isHidden = false
            return
        }
        previewCanvas.setCGImage(nil)
        previewContainer.isHidden = false
        let url = item.url
        let kind = item.kind
        previewDecodeQueue.async { [weak self] in
            let cgImage: CGImage?
            if kind == .video {
                cgImage = try? VideoPosterStore.shared.poster(for: url, maxPixelSize: 1024, stamp: version).image
            } else {
                cgImage = try? ThumbnailDecoder.decode(url: url, maxPixelSize: 1024, knownFileSize: version.size).image
            }
            guard let cgImage else { return }
            ThumbnailMemoryStore.shared.store(DecodedPreview(image: cgImage), url: url, version: version, edge: 1024)
            DispatchQueue.main.async {
                guard let self, self.requestToken == token, self.currentURL == url else { return }
                self.previewCanvas.setCGImage(cgImage)
                self.previewContainer.isHidden = false
            }
        }
    }

    /// Test hooks: what the panel is currently showing.
    var rowCountForTesting: Int { rows.count }
    var hasPreviewImageForTesting: Bool { !previewContainer.isHidden && previewCanvas.currentImage != nil }
    var subtitleForTesting: String { statusLabel.stringValue }
    /// The identity block, so a layout test can prove it is not under the toolbar.
    var headerForTesting: NSView { header }
    func containsTagForTesting(_ fragment: String) -> Bool {
        rows.contains { row in
            if case .row(let metadataRow) = row {
                return metadataRow.tagName.localizedCaseInsensitiveContains(fragment)
                    || metadataRow.label.localizedCaseInsensitiveContains(fragment)
            }
            return false
        }
    }

    /// Menu entry point: re-runs exiftool for the current photo.
    func reloadMetadataFromMenu() { reloadMetadata() }

    @objc func reloadMetadata() {
        guard let url = currentURL else { return }
        MetadataStore.shared.clear()
        loadedStamp = nil
        pendingDeferredApply = nil
        requestToken += 1
        let token = requestToken
        rows = [.section(title: "正在重新运行 exiftool…", symbol: "hourglass")]
        reloadTable()
        spinner.startAnimation(nil)
        MetadataStore.shared.request(for: url) { [weak self] result in
            guard let self, token == self.requestToken, let item = self.currentItem else { return }
            self.apply(result, item: item)
        }
    }

    @objc private func modeChanged() {
        let raw = modeControl.selectedSegment == 1
        scroll.isHidden = raw
        rawScroll.isHidden = !raw
        searchField.isHidden = raw
        if raw { loadRawDump() }
    }

    private func loadRawDump() {
        guard let url = currentURL else { return }
        if let rawDump {
            rawTextView.string = rawDump
            return
        }
        rawTextView.string = "正在运行 exiftool…"
        let stamp = currentItem.map { (size: $0.size, modified: $0.modifiedInterval) }
        MetadataStore.shared.requestRaw(for: url, stamp: stamp) { [weak self] dump in
            guard let self else { return }
            self.rawDump = dump
            self.rawTextView.string = dump.isEmpty ? "exiftool 没有输出" : dump
        }
    }

    @objc private func searchChanged() { rebuildRows() }

    /// Menu and shortcut entry point for "复制 EXIF".
    func copyMetadata() { copyAll() }

    @objc private func copyAll() {
        let text: String
        if modeControl.selectedSegment == 1 {
            text = rawDump ?? rawTextView.string
        } else if let metadata {
            text = MetadataPresenter.plainText(for: metadata)
        } else {
            text = ""
        }
        guard !text.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        flashCopyConfirmation()
    }

    private func flashCopyConfirmation() {
        let original = copyButton.image
        copyButton.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: "已复制")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.copyButton.image = original
        }
    }
}

extension InspectorView: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case .section(let title, let symbol):
            let cell = tableView.makeView(withIdentifier: InspectorSectionCell.identifier, owner: self) as? InspectorSectionCell
                ?? InspectorSectionCell()
            cell.configure(title: title, symbol: symbol)
            return cell
        case .row(let metadataRow):
            let cell = tableView.makeView(withIdentifier: InspectorTagCell.identifier, owner: self) as? InspectorTagCell
                ?? InspectorTagCell()
            cell.configure(row: metadataRow, width: max(160, table.bounds.width > 1 ? table.bounds.width : Self.preferredWidth))
            return cell
        }
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if row >= 0, row < rowHeights.count {
            return rowHeights[row]
        }
        let width = max(160, table.bounds.width > 1 ? table.bounds.width : Self.preferredWidth)
        switch rows[row] {
        case .section: return 30
        case .row(let metadataRow): return InspectorTagCell.height(for: metadataRow, width: width)
        }
    }
}

/// One group heading: a small symbol and the section's name (zero Auto Layout constraints).
private final class InspectorSectionCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("InspectorSection")
    private static let titleFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
    private static let titleHeight = ceil(titleFont.ascender - titleFont.descender + 2)
    private static var symbolCache: [String: NSImage] = [:]
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        autoresizesSubviews = false
        identifier = Self.identifier
        icon.contentTintColor = NSColor.tertiaryLabelColor
        label.font = Self.titleFont
        label.textColor = NSColor.secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        addSubview(icon)
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        let iconY = round((bounds.height - 13) * 0.5) + 3
        let iconRect = NSRect(x: 14, y: iconY, width: 13, height: 13)
        if icon.frame != iconRect { icon.frame = iconRect }
        let labelRect = NSRect(x: 33,
                               y: round(iconRect.midY - Self.titleHeight * 0.5),
                               width: max(0, bounds.width - 47),
                               height: Self.titleHeight)
        if label.frame != labelRect { label.frame = labelRect }
    }

    func configure(title: String, symbol: String) {
        label.stringValue = title
        if symbol.isEmpty {
            icon.image = nil
        } else if let cached = Self.symbolCache[symbol] {
            icon.image = cached
        } else if let created = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            Self.symbolCache[symbol] = created
            icon.image = created
        } else {
            icon.image = nil
        }
        needsLayout = true
    }
}

/// Two-line row: the exiftool tag name above its Chinese label on the left, value on the right.
///
/// The value column starts after the label and runs to the trailing edge, so the two never
/// overlap; a long value wraps inside its own column and the row grows by measurement.
/// Laid out via direct frame calculation so uncollapsing the inspector never injects 120+ constraints
/// into the window's root `NSISEngine`.
private final class InspectorTagCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("InspectorTag")
    private static let leadingInset: CGFloat = 14
    private static let trailingInset: CGFloat = 14
    private static let columnGap: CGFloat = 10
    private static let labelFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)
    private static let tagFont = NSFont.monospacedSystemFont(ofSize: 9, weight: .regular)
    private static let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    private static let labelLineHeight: CGFloat = ceil(labelFont.ascender - labelFont.descender + 2)
    private static let tagLineHeight: CGFloat = ceil(tagFont.ascender - tagFont.descender + 2)
    private static let leftColumnHeight: CGFloat = labelLineHeight + tagLineHeight - 1
    private static let valueMeasureAttributes: [NSAttributedString.Key: Any] = {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byCharWrapping
        return [.font: valueFont, .paragraphStyle: paragraph]
    }()
    private static var labelWidthCache: [String: CGFloat] = [:]

    private let label = NSTextField(labelWithString: "")
    private let tagLabel = NSTextField(labelWithString: "")
    private let value = NSTextField(wrappingLabelWithString: "")
    private var currentLabelColumn: CGFloat = 96

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        autoresizesSubviews = false
        identifier = Self.identifier
        label.font = Self.labelFont
        label.textColor = Theme.primaryText
        label.lineBreakMode = .byTruncatingTail
        tagLabel.font = Self.tagFont
        tagLabel.textColor = NSColor.tertiaryLabelColor
        tagLabel.lineBreakMode = .byTruncatingTail
        value.font = Self.valueFont
        value.textColor = Theme.primaryText
        value.alignment = .right
        value.isSelectable = true
        value.maximumNumberOfLines = 0
        value.lineBreakMode = .byCharWrapping
        for subview in [label, tagLabel, value] { addSubview(subview) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        let w = bounds.width > 1 ? bounds.width : InspectorView.preferredWidth
        let cap = max(70, (w - Self.leadingInset - Self.trailingInset) * 0.42)
        let labelCol = min(cap, max(44, currentLabelColumn))
        let valueWidth = max(60, w - Self.leadingInset - Self.trailingInset - labelCol - Self.columnGap)

        let labelRect = NSRect(x: Self.leadingInset, y: 6, width: labelCol, height: Self.labelLineHeight)
        if label.frame != labelRect { label.frame = labelRect }

        let tagRect = NSRect(x: Self.leadingInset, y: 6 + Self.labelLineHeight - 1,
                             width: labelCol, height: Self.tagLineHeight)
        if tagLabel.frame != tagRect { tagLabel.frame = tagRect }

        let valueRect = NSRect(x: w - Self.trailingInset - valueWidth,
                               y: 6,
                               width: valueWidth,
                               height: max(Self.labelLineHeight, bounds.height - 10))
        if value.frame != valueRect { value.frame = valueRect }
    }

    func configure(row: MetadataRow, width: CGFloat) {
        let metrics = Self.metrics(for: row, width: width)
        currentLabelColumn = metrics.labelColumn
        label.stringValue = row.label
        tagLabel.stringValue = row.tagName
        value.stringValue = row.value
        let color = row.isNotice ? NSColor.systemOrange : Theme.primaryText
        label.textColor = color
        value.textColor = color
        value.toolTip = row.value.count > 24 ? row.value : nil
        needsLayout = true
    }

    func updateLayoutWidth(_ width: CGFloat, row: MetadataRow) {
        let metrics = Self.metrics(for: row, width: width)
        if abs(currentLabelColumn - metrics.labelColumn) > 0.5 {
            currentLabelColumn = metrics.labelColumn
        }
        needsLayout = true
    }

    /// The label column keeps the width it needs up to 42% of the panel; whatever is left over is
    /// the value's, which is why a long path can never squeeze the label out of the way.
    private static func metrics(for row: MetadataRow, width: CGFloat) -> (labelColumn: CGFloat, valueWidth: CGFloat) {
        let cap = max(70, (width - leadingInset - trailingInset) * 0.42)
        let wanted: CGFloat
        if let cached = labelWidthCache[row.label] {
            wanted = cached
        } else {
            let measured = ceil((row.label as NSString).size(withAttributes: [.font: labelFont]).width)
            if labelWidthCache.count >= 512 { labelWidthCache.removeAll(keepingCapacity: true) }
            labelWidthCache[row.label] = measured
            wanted = measured
        }
        let labelColumn = min(cap, max(44, wanted))
        let valueWidth = max(60, width - leadingInset - trailingInset - labelColumn - columnGap)
        return (labelColumn, valueWidth)
    }

    /// Measured, not guessed: short single-line ASCII values skip CoreText directly; multi-line or CJK
    /// values measure against the cached static paragraph attributes.
    static func height(for row: MetadataRow, width: CGFloat) -> CGFloat {
        let metrics = metrics(for: row, width: width)
        let utf8 = row.value.utf8
        if CGFloat(utf8.count) * 8.8 <= metrics.valueWidth,
           utf8.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }) {
            return 34
        }
        let bounds = (row.value as NSString).boundingRect(
            with: NSSize(width: metrics.valueWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: valueMeasureAttributes)
        let content = max(leftColumnHeight, ceil(bounds.height))
        return min(120, max(34, content + 12))
    }
}
