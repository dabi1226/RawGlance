import AppKit
import PhotoBrowserCore

/// 展开状态跟随面板。搜索时临时显示命中的详情，清空后恢复用户展开的项目。
struct InspectorDisclosure {
    enum Row {
        case section(title: String, symbol: String)
        case group(title: String, expanded: Bool)
        case exposure(String)
        case row(MetadataRow)
    }

    private(set) var expanded: Set<String> = []
    private(set) var query = ""
    private(set) var rows: [Row] = []
    private(set) var copyText = ""
    private var sections: [MetadataSection] = []
    private var overview: MetadataPresenter.Overview?

    mutating func present(_ metadata: ExifMetadata, query: String) {
        sections = MetadataPresenter.sections(for: metadata)
        overview = MetadataPresenter.overview(for: metadata)
        filter(query)
    }

    mutating func clear() {
        sections = []
        overview = nil
        rows = []
        copyText = ""
    }

    mutating func toggle(_ title: String) {
        guard query.isEmpty else { return }
        if !expanded.insert(title).inserted { expanded.remove(title) }
        filter("")
    }

    mutating func filter(_ text: String) {
        query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let searching = !query.isEmpty
        var output: [Row] = []
        var copy: [String] = []
        func append(_ row: MetadataRow) {
            output.append(.row(row))
            copy.append("\(row.label)\t\(row.value)")
        }

        if !searching, let overview {
            if !overview.exposure.isEmpty {
                output.append(.exposure(overview.exposure))
                copy.append(overview.exposure)
            }
            overview.rows.forEach(append)
        }
        for section in sections {
            if section.rows.first?.isNotice == true {
                // 警告不能藏进折叠项。搜索别的字段时仍提示，但不混进复制结果。
                var warnings: [Row] = []
                for row in section.rows {
                    warnings.append(.row(row))
                    if !searching || matches(row, in: section) { copy.append("\(row.label)\t\(row.value)") }
                }
                output.insert(contentsOf: warnings, at: 0)
            } else if searching {
                let matches = section.rows.filter { self.matches($0, in: section) }
                guard !matches.isEmpty else { continue }
                output.append(.section(title: section.title, symbol: section.symbol))
                matches.forEach(append)
            } else {
                let open = expanded.contains(section.title)
                output.append(.group(title: section.title, expanded: open))
                if open {
                    // 相机原值与计算值经常同时存在。展开只展示一份相同读数，搜索和完整复制保留来源。
                    var seen = Set<String>()
                    for row in section.rows {
                        let name = row.equivalenceKey
                        if seen.insert(name + "\0" + row.value).inserted { append(row) }
                    }
                }
            }
        }
        if output.isEmpty || (searching && copy.isEmpty) {
            output.append(.section(title: searching ? L("没有匹配的标签") : L("没有可显示的标签"), symbol: "magnifyingglass"))
        }
        rows = output
        copyText = copy.joined(separator: "\n")
    }

    private func matches(_ row: MetadataRow, in section: MetadataSection) -> Bool {
        section.title.localizedCaseInsensitiveContains(query) ||
            row.label.localizedCaseInsensitiveContains(query) ||
            row.key.localizedCaseInsensitiveContains(query) ||
            row.value.localizedCaseInsensitiveContains(query)
    }
}

/// 直接向显示层交付预览，避免推拉信息栏时重复缩放图像。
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
    private let previewContainer = AppearanceAwareView()
    private let previewCanvas = InspectorPreviewCanvas()
    private let preview = AuxiliaryPreview()
    private var videoInfoToken: VideoPosterStore.InfoToken?
    var previewVolume: () -> VolumeKind = { .unknown }
    private let metadataOwner = UUID()
    private var metadataWork: DispatchWorkItem?
    private var loadingMetadata = false
    private let titleLabel = Theme.label(L("元数据"), size: 13, weight: .semibold, color: Theme.primaryText)
    private let subtitleLabel = Theme.label("", size: 11)
    var onReload: (() -> Void)?
    var onMetadataLoaded: ((MediaItem, ExifMetadata) -> Void)?
    var isShowingRaw: Bool { modeControl.selectedSegment == 1 }
    private let modeControl = NSSegmentedControl(labels: [L("信息"), L("原始")], trackingMode: .selectOne, target: nil, action: nil)
    private let searchField = BrowserSearchField()
    private let header = NSStackView()
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let rawTextView = BrowserTextView()
    private let rawScroll = NSScrollView()
    private let spinner = NSProgressIndicator()
    private let copyButton = NSButton()
    private let revealButton = NSButton()
    private var disclosure = InspectorDisclosure()
    private var rows: [InspectorDisclosure.Row] = []
    private var rowHeights: [CGFloat] = []
    private var metadata: ExifMetadata?
    private var readError: String?
    private var retryAfter: TimeInterval = 0
    private var rawDump: String?
    private var currentURL: URL?
    private var currentItem: MediaItem?
    private var loadedStamp: MediaVersion?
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

        previewContainer.translatesAutoresizingMaskIntoConstraints = false
        previewContainer.fillColor = NSColor.labelColor.withAlphaComponent(0.04)
        previewContainer.layer?.cornerRadius = 8
        previewContainer.layer?.masksToBounds = true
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
        header.setViews([previewContainer, titleLabel, subtitleLabel], in: .leading)
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = 4
        header.detachesHiddenViews = true
        header.translatesAutoresizingMaskIntoConstraints = false
        previewContainer.trailingAnchor.constraint(equalTo: header.trailingAnchor).isActive = true

        modeControl.selectedSegment = 0
        modeControl.segmentStyle = .rounded
        // 选中段用系统默认配色（强调色）：以前压成中性灰，整个面板看着没上色。
        if #available(macOS 27.0, *) { modeControl.role = .tabs }
        modeControl.controlSize = .small
        modeControl.translatesAutoresizingMaskIntoConstraints = false
        modeControl.target = self
        modeControl.action = #selector(modeChanged)

        copyButton.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: L("复制"))
        copyButton.bezelStyle = .texturedRounded
        copyButton.isBordered = false
        copyButton.toolTip = L("复制元数据")
        copyButton.target = self
        copyButton.action = #selector(chooseCopyScope)
        revealButton.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: L("重新读取"))
        revealButton.bezelStyle = .texturedRounded
        revealButton.isBordered = false
        revealButton.toolTip = L("重新读取元数据")
        revealButton.target = self
        revealButton.action = #selector(reloadMetadata)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false

        // 同一位置提供当前显示、完整元数据与原始输出的复制入口。
        let controls = NSStackView(views: [modeControl, NSView(), spinner, copyButton, revealButton])
        controls.orientation = .horizontal
        controls.spacing = 6
        controls.translatesAutoresizingMaskIntoConstraints = false
        controls.setHuggingPriority(.defaultLow, for: .horizontal)

        searchField.placeholderString = L("搜索元数据")
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.target = self
        searchField.action = #selector(searchChanged)
        searchField.sendsSearchStringImmediately = true
        searchField.controlSize = .small

        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("main")))
        table.headerView = nil
        table.dataSource = self
        table.delegate = self
        table.rowHeight = 24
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
            case .section, .group: return 29
            case .exposure: return 32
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
        rows = [.section(title: L("尚未选择文件"), symbol: "info.circle")]
        reloadTable()
        titleLabel.stringValue = L("元数据")
        titleLabel.toolTip = nil
        subtitleLabel.stringValue = ""
        copyButton.isEnabled = false
        revealButton.isEnabled = false
        modeControl.isEnabled = false
        subtitleLabel.toolTip = nil
        spinner.stopAnimation(nil)
    }

    /// Shows what can be shown synchronously, then asks EXIFTool in the background.
    func show(item: MediaItem?) {
        if let item, currentItem == item, previewCanvas.currentImage == nil, item.kind.hasPoster,
           let image = previewImageProvider?(item) {
            preview.cancel()
            previewCanvas.setCGImage(image)
            previewContainer.isHidden = false
        }
        if let item, currentItem == item, loadingMetadata { return }
        if let item, currentItem == item, item.url.isSSHLibrary, item.isNativelyPlayableVideo,
           videoInfoToken != nil || loadedStamp == item.version {
            if !preview.isPending, previewCanvas.currentImage == nil {
                updatePreviewThumbnail(for: item, token: requestToken)
            }
            return
        }
        if let item, currentItem == item, readError != nil,
           ProcessInfo.processInfo.systemUptime < retryAfter,
           MetadataStore.shared.cached(for: item.url, stamp: item.version) == nil { return }
        // 重开同一文件时保留详情、滚动位置和已加载的预览。
        if let item, !item.isDirectory,
           currentURL == item.url,
           loadedStamp == item.version,
           metadata != nil {
            currentItem = item
            if isShowingRaw && rawDump == nil { loadRawDump() }
            if item.kind.hasPoster, !preview.isPending, previewCanvas.currentImage == nil {
                updatePreviewThumbnail(for: item, token: requestToken)
            }
            return
        }
        let changingFile = currentURL != item?.url
        cancelPendingReads()
        let token = requestToken
        rawTextView.string = ""
        readError = nil
        copyButton.isEnabled = false
        revealButton.isEnabled = item?.isDirectory == false && (item?.url.isFileURL == true || item?.isPhoto == true)
        modeControl.isEnabled = revealButton.isEnabled
        rawScroll.isHidden = !isShowingRaw || !modeControl.isEnabled
        scroll.isHidden = !rawScroll.isHidden
        searchField.isHidden = !rawScroll.isHidden || !modeControl.isEnabled
        metadata = nil
        disclosure.clear()
        subtitleLabel.toolTip = nil
        loadedStamp = nil
        rawDump = nil
        currentItem = item
        guard let item else { currentURL = nil; showPlaceholder(); return }
        if item.url.isSSHLibrary, item.isNativelyPlayableVideo {
            currentURL = item.url
            titleLabel.stringValue = item.name
            titleLabel.toolTip = item.url.libraryPath
            updatePreviewThumbnail(for: item, token: token)
            showVideoInfo(for: item, info: VideoPosterStore.shared.cachedInfo(for: item.url, stamp: item.version))
            let subscription = VideoPosterStore.InfoToken()
            videoInfoToken = subscription
            VideoPosterStore.shared.info(for: item.url, stamp: item.version, token: subscription) { [weak self] info in
                guard let self, self.requestToken == token, self.currentItem == item else { return }
                self.videoInfoToken = nil
                if let info {
                    self.loadedStamp = item.version
                    self.showVideoInfo(for: item, info: info)
                }
            }
            return
        }
        if item.isDirectory || (item.url.isSSHLibrary && !item.isPhoto) {
            currentURL = nil
            previewCanvas.setCGImage(nil)
            previewContainer.isHidden = true
            titleLabel.stringValue = item.name
            titleLabel.toolTip = item.url.libraryPath
            subtitleLabel.stringValue = item.isDirectory ? L("文件夹") :
                (item.kind == .video ? L("系统无法播放") : L("不支持预览此文件"))
            subtitleLabel.toolTip = nil
            rows = []
            reloadTable()
            spinner.stopAnimation(nil)
            return
        }
        currentURL = item.url
        if changingFile {
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
            rawScroll.contentView.scroll(to: .zero)
            rawScroll.reflectScrolledClipView(rawScroll.contentView)
        }
        updatePreviewThumbnail(for: item, token: token)
        titleLabel.stringValue = item.name
        titleLabel.toolTip = item.url.libraryPath
        subtitleLabel.stringValue = Self.subtitle(for: item)
        let stamp = item.version
        if let cached = MetadataStore.shared.cached(for: item.url, stamp: stamp) {
            apply(cached, item: item)
            if isShowingRaw { loadRawDump() }
            return
        }
        if isShowingRaw { rawTextView.string = L("正在读取元数据…") }
        rows = [.section(title: L("正在读取元数据…"), symbol: "hourglass")]
        reloadTable()
        loadingMetadata = true
        spinner.startAnimation(nil)
        // Selection, title and cached pixels follow every key. Start an external
        // reader only if the user actually pauses on this item.
        let work = DispatchWorkItem { [weak self] in
            guard let self, token == self.requestToken else { return }
            self.metadataWork = nil
            if self.isShowingRaw { self.loadRawDump() }
            MetadataStore.shared.request(for: item.url, stamp: stamp, owner: self.metadataOwner) { [weak self] result in
                guard let self, token == self.requestToken else { return }
                if self.isCurrentlySliding {
                    self.pendingDeferredApply = (token: token, result: result, item: item)
                    return
                }
                self.apply(result, item: item)
            }
        }
        metadataWork = work
        let delay: TimeInterval = item.isPhoto && item.size <= 128 * 1024 * 1024 ? 0.12 : 0.35
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// `MP4 视频 · 990.9 MB · 8:42`, the line under the file's name.
    private static func subtitle(for item: MediaItem) -> String {
        var parts = [item.kind.localizedName]
        parts.append(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
        if item.kind == .video, !item.isNativelyPlayableVideo {
            parts.append(L("系统无法播放"))
        } else if item.kind == .video,
                  let info = VideoPosterStore.shared.cachedInfo(for: item.url,
                                                                stamp: item.version),
                  info.hasDuration {
            parts.append(info.durationText)
        }
        return parts.joined(separator: " · ")
    }

    private func apply(_ result: Result<ExifMetadata, Error>, item: MediaItem) {
        loadingMetadata = false
        spinner.stopAnimation(nil)
        subtitleLabel.stringValue = Self.subtitle(for: item)
        switch result {
        case .success(let metadata):
            self.metadata = metadata
            copyButton.isEnabled = !isShowingRaw || rawDump?.isEmpty == false
            self.loadedStamp = item.version
            subtitleLabel.toolTip = L("exiftool %@ · %@ 个标签", metadata.version ?? "", String(metadata.tags.count))
            disclosure.present(metadata, query: searchField.stringValue)
            rows = disclosure.rows
            reloadTable()
            onMetadataLoaded?(item, metadata)
        case .failure(let error):
            metadata = nil
            loadedStamp = nil
            let reason = ExifTool.describe(error)
            retryAfter = ProcessInfo.processInfo.systemUptime + 5
            readError = reason
            rows = [.section(title: reason, symbol: "exclamationmark.triangle")]
            if isShowingRaw && rawDump?.isEmpty != false { rawTextView.string = reason }
            reloadTable()
        }
    }

    private func toggleGroup(_ title: String) {
        guard metadata != nil, !isShowingRaw else { return }
        disclosure.toggle(title)
        rows = disclosure.rows
        reloadTable()
    }

    /// Remote video details come from the same asset as the poster. Never
    /// download a full movie merely to feed the photo metadata inspector.
    private func showVideoInfo(for item: MediaItem, info: VideoPosterInfo?) {
        subtitleLabel.stringValue = Self.subtitle(for: item)
        rows = [.section(title: L("视频"), symbol: "film"),
                .row(MetadataRow(label: L("文件类型"), tagName: "FileType",
                                 value: item.url.pathExtension.uppercased(), isLong: false))]
        if let info {
            if info.hasDuration {
                rows.append(.row(MetadataRow(label: L("时长"), tagName: "Duration", value: info.durationText, isLong: false)))
            }
            if MediaLimits.acceptsVideo(info.pixelSize) {
                let size = "\(Int(info.pixelSize.width)) × \(Int(info.pixelSize.height))"
                rows.append(.row(MetadataRow(label: L("尺寸"), tagName: "ImageSize", value: size, isLong: false)))
            }
        }
        reloadTable()
    }

    private func updatePreviewThumbnail(for item: MediaItem, token: Int) {
        guard item.kind.hasPoster else {
            previewCanvas.setCGImage(nil)
            previewContainer.isHidden = true
            return
        }
        let version = item.version
        if let hit = previewImageProvider?(item)
            ?? ThumbnailMemoryStore.shared.preview(url: item.url, version: version, edge: 256)?.image {
            previewCanvas.setCGImage(hit)
            previewContainer.isHidden = false
            return
        }
        previewCanvas.setCGImage(nil)
        previewContainer.isHidden = false
        preview.load(item, edge: 1024, volume: previewVolume(), cached: { [weak self] in
            self?.previewImageProvider?(item)
        }) { [weak self] image in
            guard let self, self.requestToken == token, self.currentItem == item, let image else { return }
            self.previewCanvas.setCGImage(image)
            self.previewContainer.isHidden = false
        }
    }

    /// Test hooks: what the panel is currently showing.
    var rowCountForTesting: Int { rows.count }
    var hasPreviewImageForTesting: Bool { !previewContainer.isHidden && previewCanvas.currentImage != nil }
    var subtitleForTesting: String { subtitleLabel.toolTip ?? subtitleLabel.stringValue }
    /// The identity block, so a layout test can prove it is not under the toolbar.
    var headerForTesting: NSView { header }
    func containsTagForTesting(_ fragment: String) -> Bool {
        // 文件名与大小已在预览下方展示，即使文件详情处于收起状态。
        if let tag = metadata?.tags.first(where: { $0.name == fragment && $0.group == "File" }) {
            if tag.name == "FileName", tag.raw == titleLabel.stringValue { return true }
            if tag.name == "FileSize", let size = Int64(tag.raw),
               subtitleLabel.stringValue.contains(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) {
                return true
            }
        }
        return rows.contains { row in
            if case .row(let metadataRow) = row {
                return metadataRow.tagName.localizedCaseInsensitiveContains(fragment)
                    || metadataRow.label.localizedCaseInsensitiveContains(fragment)
            }
            return false
        }
    }

    func cancelPendingReads() {
        videoInfoToken = nil
        requestToken &+= 1
        metadataWork?.cancel()
        metadataWork = nil
        preview.cancel()
        loadingMetadata = false
        pendingDeferredApply = nil
        MetadataStore.shared.cancelPending(for: metadataOwner)
        spinner.stopAnimation(nil)
    }

    func releasePreview() {
        preview.cancel()
        previewCanvas.setCGImage(nil)
    }

    func invalidateCachedContent() {
        cancelPendingReads()
        releasePreview()
        loadedStamp = nil
        metadata = nil
        readError = nil
        disclosure.clear()
        subtitleLabel.toolTip = nil
        rawDump = nil
        rawTextView.string = ""
        copyButton.isEnabled = false
        if !rows.isEmpty {
            rows = []
            reloadTable()
        }
    }

    @objc func reloadMetadata() { onReload?() }

    @objc private func modeChanged() {
        let raw = modeControl.selectedSegment == 1
        scroll.isHidden = raw
        rawScroll.isHidden = !raw
        searchField.isHidden = raw
        copyButton.isEnabled = raw ? rawDump?.isEmpty == false : metadata != nil
        copyButton.toolTip = raw ? L("复制原始输出") : L("复制元数据")
        if raw { loadRawDump() }
    }

    private func loadRawDump() {
        guard let url = currentURL else { return }
        if let rawDump {
            rawTextView.string = rawDump.isEmpty ? readError ?? L("没有原始元数据") : rawDump
            return
        }
        rawTextView.string = L("正在运行 exiftool…")
        let stamp = currentItem?.version
        let token = requestToken
        MetadataStore.shared.requestRawResult(for: url, stamp: stamp, owner: metadataOwner) { [weak self] result in
            guard let self, self.requestToken == token, self.currentURL == url else { return }
            switch result {
            case .success(let dump):
                self.rawDump = dump
                if self.isShowingRaw { self.copyButton.isEnabled = !dump.isEmpty }
                self.rawTextView.string = dump.isEmpty ? self.readError ?? L("没有原始元数据") : dump
            case .failure(let error):
                self.rawDump = nil
                if self.isShowingRaw { self.copyButton.isEnabled = false }
                self.rawTextView.string = ExifTool.describe(error)
            }
        }
    }

    @objc private func searchChanged() {
        guard metadata != nil else { return }
        disclosure.filter(searchField.stringValue)
        rows = disclosure.rows
        reloadTable()
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    @objc private func chooseCopyScope() {
        if isShowingRaw {
            copy(rawDump ?? "")
            return
        }
        guard metadata != nil else { return }
        let menu = NSMenu(title: L("复制元数据"))
        menu.autoenablesItems = false
        let title = disclosure.query.isEmpty ? L("复制当前显示的参数") : L("复制筛选结果")
        let current = menu.addItem(withTitle: title, action: #selector(copyVisible(_:)), keyEquivalent: "")
        current.isEnabled = !disclosure.copyText.isEmpty
        let full = menu.addItem(withTitle: L("复制全部元数据"), action: #selector(copyAll(_:)), keyEquivalent: "")
        for item in [current, full] {
            item.target = self
            item.tag = requestToken
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: copyButton.bounds.maxY + 3), in: copyButton)
    }

    @objc private func copyVisible(_ sender: NSMenuItem) {
        guard sender.tag == requestToken else { return }
        copy(disclosure.copyText)
    }

    @objc private func copyAll(_ sender: NSMenuItem) {
        guard sender.tag == requestToken, let metadata else { return }
        copy(MetadataPresenter.plainText(for: metadata))
    }

    private func copy(_ text: String) {
        guard !text.isEmpty else { return }
        let pasteboard = AppPreferences.pasteboard
        pasteboard.clearContents()
        if pasteboard.setString(text, forType: .string) { flashCopyConfirmation() }
    }

    private func flashCopyConfirmation() {
        let original = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: L("复制"))
        copyButton.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: L("已复制"))
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.copyButton.image = original
        }
    }
}

extension InspectorView: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case .exposure(let text):
            let id = NSUserInterfaceItemIdentifier("InspectorExposure")
            let label = tableView.makeView(withIdentifier: id, owner: self) as? NSTextField
                ?? BrowserTextField(labelWithString: "")
            label.identifier = id
            label.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
            label.alignment = .center
            label.lineBreakMode = .byTruncatingTail
            label.toolTip = text
            label.stringValue = text
            label.isSelectable = true
            return label
        case .group(let title, let expanded):
            let cell = tableView.makeView(withIdentifier: InspectorDisclosureCell.identifier, owner: self) as? InspectorDisclosureCell
                ?? InspectorDisclosureCell()
            cell.configure(title: title, expanded: expanded) { [weak self] in self?.toggleGroup(title) }
            return cell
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
        case .section, .group: return 29
        case .exposure: return 32
        case .row(let metadataRow): return InspectorTagCell.height(for: metadataRow, width: width)
        }
    }
}

/// 整行可点击，展开状态同时提供给辅助功能。复用行时更新回调和箭头。
private final class InspectorDisclosureCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("InspectorDisclosure")
    private let button = NSButton()
    private var toggle: (() -> Void)?

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        autoresizesSubviews = false
        button.isBordered = false
        button.imagePosition = .imageLeading
        button.imageHugsTitle = true
        button.alignment = .left
        button.font = .systemFont(ofSize: 12, weight: .semibold)
        button.target = self
        button.action = #selector(pressed)
        addSubview(button)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        button.frame = bounds.insetBy(dx: 12, dy: 0)
    }

    func configure(title: String, expanded: Bool, toggle: @escaping () -> Void) {
        self.toggle = toggle
        button.title = title
        button.image = NSImage(systemSymbolName: expanded ? "chevron.down" : "chevron.right",
                               accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        button.setAccessibilityLabel((expanded ? L("收起") : L("展开")) + " " + title)
    }

    @objc private func pressed() { toggle?() }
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

/// 左侧只显示字段名，完整的 ExifTool 来源键可悬停查看。
private final class InspectorTagCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("InspectorTag")
    private static let leadingInset: CGFloat = 14
    private static let trailingInset: CGFloat = 14
    private static let columnGap: CGFloat = 10
    private static let labelFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)
    private static let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    private static let labelLineHeight: CGFloat = ceil(labelFont.ascender - labelFont.descender + 2)
    private static let valueMeasureAttributes: [NSAttributedString.Key: Any] = {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byCharWrapping
        return [.font: valueFont, .paragraphStyle: paragraph]
    }()
    private static var labelWidthCache: [String: CGFloat] = [:]

    private let label = NSTextField(labelWithString: "")
    private let value = BrowserTextField(wrappingLabelWithString: "")
    private var currentLabelColumn: CGFloat = 96

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        autoresizesSubviews = false
        identifier = Self.identifier
        label.font = Self.labelFont
        label.textColor = Theme.primaryText
        label.lineBreakMode = .byTruncatingTail
        value.font = Self.valueFont
        value.textColor = Theme.primaryText
        value.alignment = .right
        value.isSelectable = true
        value.maximumNumberOfLines = 0
        value.lineBreakMode = .byCharWrapping
        for subview in [label, value] { addSubview(subview) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        let w = bounds.width > 1 ? bounds.width : InspectorView.preferredWidth
        let cap = max(70, (w - Self.leadingInset - Self.trailingInset) * 0.42)
        let labelCol = min(cap, max(44, currentLabelColumn))
        let valueWidth = max(60, w - Self.leadingInset - Self.trailingInset - labelCol - Self.columnGap)

        let labelRect = NSRect(x: Self.leadingInset, y: 4, width: labelCol, height: Self.labelLineHeight)
        if label.frame != labelRect { label.frame = labelRect }

        let valueRect = NSRect(x: w - Self.trailingInset - valueWidth,
                               y: 4,
                               width: valueWidth,
                               height: max(Self.labelLineHeight, bounds.height - 8))
        if value.frame != valueRect { value.frame = valueRect }
    }

    func configure(row: MetadataRow, width: CGFloat) {
        let metrics = Self.metrics(for: row, width: width)
        currentLabelColumn = metrics.labelColumn
        label.stringValue = row.label
        label.toolTip = row.key
        value.stringValue = row.value
        label.textColor = row.isNotice ? .systemOrange : .secondaryLabelColor
        value.textColor = row.isNotice ? .systemOrange : .labelColor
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
        let labelColumn = min(cap, max(75, wanted))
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
            return 24
        }
        let bounds = (row.value as NSString).boundingRect(
            with: NSSize(width: metrics.valueWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: valueMeasureAttributes)
        let content = max(labelLineHeight, ceil(bounds.height))
        return min(120, max(24, content + 8))
    }
}
