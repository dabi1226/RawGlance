import AppKit
import AVKit
import PhotoBrowserCore

/// Full-window single-photo view: the fast `ImageCanvas` preview, the filmstrip, and inline
/// video playback for containers AVFoundation can open natively.
///
/// Video decoding is never hand-rolled here: `.mov/.mp4/.m4v` go straight to AVPlayer, and a
/// container the system cannot open is reported as such instead of being half-decoded.
final class SinglePhotoViewController: NSViewController, MediaThumbnailSequence {
    private let session: BrowserSession
    let canvas = ImageCanvas(frame: .zero)
    let filmstrip = FilmstripView(frame: .zero)
    private let controls = NSGlassEffectView()
    private let playButton = NSButton()
    private let progress = NSSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let prevNavGlass = NSGlassEffectView()
    private let nextNavGlass = NSGlassEffectView()
    private let backNavGlass = NSGlassEffectView()
    private let prevHotspot = NSButton()
    private let nextHotspot = NSButton()
    private var hoverHideWork: DispatchWorkItem?
    private var hoverLocationInCanvas: NSPoint?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var videoTask: Task<Void, Never>?
    private var videoURL: URL?
    private var player: AVPlayer?
    private var playerStatus: NSKeyValueObservation?
    var playerForTesting: AVPlayer? { player }
    private let notice = NSTextField(labelWithString: "")
    /// 不是图片也不是可播媒体的文件，在大图里显示成它自己的类型图标 + 说明，而不是一句解码失败。
    private let mediaIcon = NSImageView()
    let pipeline = PreviewPipeline()
    let thumbnails = ThumbnailPipeline()
    private var pixels = 1024
    private var direction = 1
    private var displayedIndex: Int?
    /// The URL of the photo the canvas is actually showing, used for navigation direction and
    /// to tell whether a switch is a real change.
    private var displayedURL: URL?
    private var resizeWork: DispatchWorkItem?
    private var filmstripHeight: NSLayoutConstraint!
    var onStatus: ((String) -> Void)?
    /// Set by the shell for context-menu and drag actions.
    weak var browser: BrowserController?
    var onItemShown: ((MediaItem?) -> Void)?
    /// 退出大图预览返回缩略图墙或列表（空格 / Esc / 左上角返回按钮共用）。
    var onExitPreview: (() -> Void)?
    /// 从网格或共享缩略图内存池取已解码的 1536px 图像做 0ms 垫底，原图后台解完无感替换。
    var backdropProvider: ((Int, MediaItem) -> CGImage?)?

    init(session: BrowserSession) {
        self.session = session
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Exposed for the standalone test program, which waits for the decoded frame.
    var displayedIndexForTesting: Int? { canvas.displayedImage == nil ? nil : displayedIndex }
    var previewPipeline: PreviewPipeline { pipeline }
    var filmstripView: FilmstripView { filmstrip }
    var pipelineStatsForTesting: String {
        "hits=\(pipeline.cacheHits) misses=\(pipeline.cacheMisses) displayed=\(String(describing: displayedIndex)) canvasImage=\(canvas.displayedImage != nil)"
    }

    var mediaItemCount: Int { session.items.count }
    func mediaItem(at index: Int) -> MediaItem? { session.item(at: index) }
    func thumbnail(at index: Int) -> CGImage? { pipeline.cachedPreview(index: index)?.image ?? thumbnails.preview(at: index)?.image }

    override func loadView() {
        let container = HoverTrackingContainerView()
        container.onMouseMoved = { [weak self] windowPoint in self?.handlePointerMoved(windowPoint) }
        container.onMouseExited = { [weak self] in self?.handlePointerExited() }
        view = container
        canvas.translatesAutoresizingMaskIntoConstraints = false
        filmstrip.translatesAutoresizingMaskIntoConstraints = false

        notice.translatesAutoresizingMaskIntoConstraints = false
        notice.alignment = .center
        notice.font = .systemFont(ofSize: 14)
        notice.textColor = .secondaryLabelColor
        notice.isHidden = true
        mediaIcon.translatesAutoresizingMaskIntoConstraints = false
        mediaIcon.imageScaling = .scaleProportionallyUpOrDown
        mediaIcon.isHidden = true
        for subview in [canvas, filmstrip, mediaIcon, notice] { container.addSubview(subview) }
        filmstripHeight = filmstrip.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            canvas.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor),
            canvas.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            canvas.bottomAnchor.constraint(equalTo: filmstrip.topAnchor),
            filmstrip.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            filmstrip.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            filmstrip.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            filmstripHeight,
            mediaIcon.centerXAnchor.constraint(equalTo: canvas.centerXAnchor),
            mediaIcon.centerYAnchor.constraint(equalTo: canvas.centerYAnchor, constant: -24),
            mediaIcon.widthAnchor.constraint(equalToConstant: 96),
            mediaIcon.heightAnchor.constraint(equalToConstant: 96),
            notice.centerXAnchor.constraint(equalTo: canvas.centerXAnchor),
            notice.topAnchor.constraint(equalTo: mediaIcon.bottomAnchor, constant: 16),
            notice.widthAnchor.constraint(lessThanOrEqualTo: canvas.widthAnchor, multiplier: 0.8)
        ])
        buildControls(in: container)
        buildNavigationOverlays(in: container)
        canvas.onPlayback = { [weak self] in
            guard let self else { return }
            // 视频/音频下空格负责播放与暂停；静态图片与普通文件下空格直接秒退回网格/列表（和 Quick Look 一致）。
            if !self.togglePlayback() {
                self.onExitPreview?()
            }
        }
        canvas.onExit = { [weak self] in self?.onExitPreview?() }
        filmstrip.onSelect = { [weak self] index in
            guard let self else { return }
            let isDirectory = self.session.item(at: index)?.isDirectory == true
            self.session.select(index: index)
            if isDirectory { self.browser?.openSelection() }
        }
        filmstrip.thumbnails.sourcePreview = { [weak self] index in self?.pipeline.cachedPreview(index: index) }
        // Right-click only moves the selection; a folder is not entered, and the playhead does not
        // jump. That is what keeps the menu pointed at the thumbnail the user actually clicked.
        filmstrip.onRightClick = { [weak self] index in self?.session.select(index: index) }
        // The strip offers the same menu as the grid, the list, the wall and the canvas. The click
        // has already moved the selection onto the cell that was pointed at, so the shared builder
        // can work off `clickedItem` exactly like the other views do.
        filmstrip.onContextMenu = { [weak self] index, event in
            guard let self, let browser = self.browser else { return }
            let clicked = index.flatMap { self.session.item(at: $0) }
            let menu = MediaContextMenu.make(browser: browser, clickedItem: clicked)
            self.filmstrip.presentContextMenu(menu, event, self.filmstrip)
        }
        canvas.onStep = { [weak self] delta in self?.step(delta) }
        canvas.onJump = { [weak self] last in
            guard let self else { return }
            if last { self.session.selectLast() } else { self.session.selectFirst() }
        }
        canvas.menuProvider = { [weak self] in
            guard let self, let browser = self.browser else { return nil }
            return MediaContextMenu.make(browser: browser, clickedItem: self.session.current)
        }
        canvas.onResize = { [weak self] in self?.scheduleResize() }
        canvas.onZoomChanged = { [weak self] in self?.reportStatus(); self?.scheduleResize() }
        pipeline.onReady = { [weak self] index, preview in
            guard let self else { return }
            guard let item = self.session.item(at: index),
                  item.url == self.session.current?.url else { return }
            self.present(preview, index: index)
        }
        pipeline.onFailure = { [weak self] index, message in
            guard let self, self.session.selection.contains(index) else { return }
            self.notice.stringValue = message
            self.notice.isHidden = false

        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        updateFilmstripVisibility()
    }

    // MARK: - Showing the selection

    func showSelection(reuseImage: Bool = false) {
        // The row index is not the identity of the shown photo: a re-sort can move the selected
        // entry, so everything here works from the selected item and its URL.
        guard let selected = session.current, !selected.isDirectory else {
            teardownPlayer()
            canvas.display(nil)
            displayedIndex = nil
            displayedURL = nil
            pipeline.suspend()
            notice.isHidden = true
            mediaIcon.isHidden = true
            filmstrip.reset(files: [])
            updateFilmstripVisibility()
            refreshNavigationOverlays()
            onItemShown?(nil)
            return
        }
        // The pipeline can only answer for indices it was told about, so hand it the listing
        // before asking it for anything. Without this every selection was an immediate miss.
        updateFiles()
        let index = session.items.firstIndex { $0.url == selected.url } ?? 0
        let item = session.item(at: index) ?? selected
        // Direction is derived from the last photo the canvas actually painted.
        if let previous = displayedURL, previous != item.url {
            direction = (session.items.firstIndex { $0.url == previous } ?? index) < index ? 1 : -1
        }
        if item.isPlayable {
            showMedia(item: item, index: index)
            refreshNavigationOverlays()
            onItemShown?(item)
            return
        }
        if item.kind == .other {
            showUnsupported(item: item, index: index)
            refreshNavigationOverlays()
            onItemShown?(item)
            return
        }
        teardownPlayer()
        controls.isHidden = true
        canvas.isHidden = false
        mediaIcon.isHidden = true
        filmstrip.isHidden = false
        updateFilmstripVisibility()
        filmstrip.setSelection(index)
        notice.isHidden = true
        if !reuseImage {
            if let preview = pipeline.select(index: index, pixels: pixels, direction: direction) {
                present(preview, index: index)
            } else if let failure = pipeline.failure(index: index, pixels: pixels) {
                canvas.display(nil, name: item.name)
                displayedIndex = nil
                notice.stringValue = failure
                notice.isHidden = false
            } else if let backdrop = backdropProvider?(index, item) {
                // 0ms 秒开：直接铺上网格已解码的 1536px 缩略图垫底，后台全尺寸原图解完原地提清且不重置缩放。
                let changed = displayedURL != item.url
                displayedIndex = index
                displayedURL = item.url
                canvas.display(backdrop, name: item.name, resetTransform: changed, url: item.url)
                reportStatus()
            } else {
                // Loading belongs to the selected file. Never relabel the previous picture.
                if displayedURL != item.url {
                    canvas.display(nil, name: item.name)
                    displayedIndex = nil
                    notice.stringValue = "正在读取原图…"
                    notice.isHidden = false
                }
            }
        }
        refreshNavigationOverlays()
        onItemShown?(item)
    }

    /// Keeps the preview pipeline in step with the current listing.
    private var loadedRevision = -1

    func updateFiles() {
        guard loadedRevision != session.listingRevision else { return }
        let urls = session.items.map(\.url)
        loadedRevision = session.listingRevision
        pipeline.reset(files: urls)
        filmstrip.reset(files: urls, invalidateCache: true, items: session.items)
    }

    private func present(_ preview: DecodedPreview, index: Int) {
        guard let item = session.item(at: index) else { return }
        notice.isHidden = true
        // Published only once the pixels are actually on screen: the canvas is the source of
        // truth for "this photo is being shown", not the selection. A different photo resets
        // the zoom so browsing stays predictable.
        let changed = displayedURL != item.url
        displayedIndex = index
        displayedURL = item.url
        canvas.display(preview.image, name: item.name, resetTransform: changed, url: item.url)
        onItemShown?(item)
        reportStatus()
    }

    private func reportStatus() {
        guard let index = session.selection.first, let item = session.item(at: index) else { return }
        let zoom = canvas.zoom > 1 ? String(format: " · 放大 ×%.2f（Esc 适应窗口）", Double(canvas.zoom)) : ""
        let kind = item.isPlayable ? " · \(item.kind.localizedName)" : ""
        onStatus?("\(index + 1) / \(session.items.count) · \(item.name)\(kind)\(zoom)")
    }

    // MARK: - Video and audio

    private func buildControls(in container: NSView) {
        controls.translatesAutoresizingMaskIntoConstraints = false
        controls.cornerRadius = 20
        let stack = NSStackView()
        stack.orientation = .horizontal; stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 7, left: 12, bottom: 7, right: 12)
        // 照片不给悬浮控件：缩放走 ⌘+ / ⌘- / ⌘0 和触控板，画面上不留任何东西。
        // 这一条只在视频时出现，里面只有播放和进度。
        playButton.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: "播放/暂停")
        playButton.bezelStyle = .accessoryBarAction
        playButton.target = self; playButton.action = #selector(playPressed)
        progress.target = self; progress.action = #selector(seekChanged)
        progress.widthAnchor.constraint(equalToConstant: 140).isActive = true
        for v in [playButton, progress] { stack.addArrangedSubview(v) }
        controls.contentView = stack; container.addSubview(controls)
        NSLayoutConstraint.activate([
            controls.centerXAnchor.constraint(equalTo: canvas.centerXAnchor),
            controls.bottomAnchor.constraint(equalTo: canvas.bottomAnchor, constant: -16)
        ])
        controls.isHidden = true
    }

    // MARK: - 左右悬停翻页与返回浮层（参照苹果「照片」的纯鼠标翻页体验）

    private func buildNavigationOverlays(in container: NSView) {
        func configureHotspot(_ hotspot: NSButton, action: Selector, label: String) {
            hotspot.title = ""
            hotspot.isBordered = false
            hotspot.isTransparent = true
            hotspot.target = self
            hotspot.action = action
            hotspot.toolTip = label
            hotspot.setAccessibilityLabel(label)
            hotspot.translatesAutoresizingMaskIntoConstraints = false
        }

        func buildCircleChevron(_ glass: NSGlassEffectView, symbol: String, label: String, action: Selector) {
            glass.translatesAutoresizingMaskIntoConstraints = false
            glass.cornerRadius = 22
            glass.effectIsInteractive = true
            glass.alphaValue = 0
            glass.isHidden = true

            let btn = NSButton()
            btn.isBordered = false
            btn.title = ""
            btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
                .withSymbolConfiguration(.init(pointSize: 17, weight: .semibold))
            btn.imagePosition = .imageOnly
            btn.contentTintColor = .labelColor
            btn.target = self
            btn.action = action
            btn.toolTip = label
            btn.translatesAutoresizingMaskIntoConstraints = false

            let box = NSView()
            box.addSubview(btn)
            NSLayoutConstraint.activate([
                box.widthAnchor.constraint(equalToConstant: 44),
                box.heightAnchor.constraint(equalToConstant: 44),
                btn.leadingAnchor.constraint(equalTo: box.leadingAnchor),
                btn.trailingAnchor.constraint(equalTo: box.trailingAnchor),
                btn.topAnchor.constraint(equalTo: box.topAnchor),
                btn.bottomAnchor.constraint(equalTo: box.bottomAnchor)
            ])
            glass.contentView = box
        }

        buildCircleChevron(prevNavGlass, symbol: "chevron.left", label: "上一张", action: #selector(prevPressed))
        buildCircleChevron(nextNavGlass, symbol: "chevron.right", label: "下一张", action: #selector(nextPressed))
        configureHotspot(prevHotspot, action: #selector(prevPressed), label: "上一张")
        configureHotspot(nextHotspot, action: #selector(nextPressed), label: "下一张")

        backNavGlass.translatesAutoresizingMaskIntoConstraints = false
        backNavGlass.cornerRadius = 16
        backNavGlass.effectIsInteractive = true
        backNavGlass.alphaValue = 0
        backNavGlass.isHidden = true
        let backBtn = NSButton()
        backBtn.isBordered = false
        backBtn.title = " 返回"
        backBtn.font = .systemFont(ofSize: 12.5, weight: .medium)
        backBtn.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: "返回")?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
        backBtn.imagePosition = .imageLeading
        backBtn.contentTintColor = .labelColor
        backBtn.target = self
        backBtn.action = #selector(exitPressed)
        backBtn.toolTip = "返回（空格或 Esc）"
        backBtn.translatesAutoresizingMaskIntoConstraints = false
        let backBox = NSView()
        backBox.addSubview(backBtn)
        NSLayoutConstraint.activate([
            backBox.heightAnchor.constraint(equalToConstant: 32),
            backBtn.leadingAnchor.constraint(equalTo: backBox.leadingAnchor, constant: 12),
            backBtn.trailingAnchor.constraint(equalTo: backBox.trailingAnchor, constant: -14),
            backBtn.centerYAnchor.constraint(equalTo: backBox.centerYAnchor)
        ])
        backNavGlass.contentView = backBox

        for overlay in [prevHotspot, nextHotspot, prevNavGlass, nextNavGlass, backNavGlass] {
            container.addSubview(overlay)
        }
        NSLayoutConstraint.activate([
            prevNavGlass.leadingAnchor.constraint(equalTo: canvas.leadingAnchor, constant: 18),
            prevNavGlass.centerYAnchor.constraint(equalTo: canvas.centerYAnchor),
            nextNavGlass.trailingAnchor.constraint(equalTo: canvas.trailingAnchor, constant: -18),
            nextNavGlass.centerYAnchor.constraint(equalTo: canvas.centerYAnchor),

            // 贴边的宽热区：鼠标甩到左/右边缘随手一点就能翻页，不必死瞄 44pt 小圆圈。
            prevHotspot.leadingAnchor.constraint(equalTo: canvas.leadingAnchor),
            prevHotspot.centerYAnchor.constraint(equalTo: canvas.centerYAnchor),
            prevHotspot.widthAnchor.constraint(equalToConstant: 80),
            prevHotspot.heightAnchor.constraint(equalToConstant: 220),

            nextHotspot.trailingAnchor.constraint(equalTo: canvas.trailingAnchor),
            nextHotspot.centerYAnchor.constraint(equalTo: canvas.centerYAnchor),
            nextHotspot.widthAnchor.constraint(equalToConstant: 80),
            nextHotspot.heightAnchor.constraint(equalToConstant: 220),

            backNavGlass.topAnchor.constraint(equalTo: canvas.topAnchor, constant: 12),
            backNavGlass.leadingAnchor.constraint(equalTo: canvas.leadingAnchor, constant: 16)
        ])
        refreshNavigationOverlays()
    }

    @objc private func prevPressed() {
        step(-1)
        refreshNavigationOverlays()
    }

    @objc private func nextPressed() {
        step(1)
        refreshNavigationOverlays()
    }

    @objc private func exitPressed() {
        onExitPreview?()
    }

    private func handlePointerMoved(_ windowPoint: NSPoint) {
        let local = canvas.convert(windowPoint, from: nil)
        guard canvas.bounds.contains(local) else {
            hoverLocationInCanvas = nil
            fadeNavigationOverlays(visible: false)
            return
        }
        hoverLocationInCanvas = local
        refreshNavigationOverlays()
        scheduleHoverAutoHide()
    }

    private func handlePointerExited() {
        hoverHideWork?.cancel()
        hoverLocationInCanvas = nil
        fadeNavigationOverlays(visible: false)
    }

    private func scheduleHoverAutoHide() {
        hoverHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if let point = self.hoverLocationInCanvas,
               (point.x < 92 || point.x > self.canvas.bounds.width - 92) {
                return
            }
            self.hoverLocationInCanvas = nil
            self.fadeNavigationOverlays(visible: false)
        }
        hoverHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: work)
    }

    private func refreshNavigationOverlays() {
        let hasPrev = session.canStep(-1)
        let hasNext = session.canStep(1)
        prevHotspot.isHidden = !hasPrev
        nextHotspot.isHidden = !hasNext
        guard let point = hoverLocationInCanvas, canvas.bounds.width > 0 else {
            prevNavGlass.isHidden = true
            nextNavGlass.isHidden = true
            backNavGlass.isHidden = true
            return
        }
        let nearLeft = point.x <= max(110, canvas.bounds.width * 0.25)
        let nearRight = point.x >= min(canvas.bounds.width - 110, canvas.bounds.width * 0.75)
        prevNavGlass.isHidden = !hasPrev
        nextNavGlass.isHidden = !hasNext
        backNavGlass.isHidden = false
        prevNavGlass.alphaValue = hasPrev ? (nearLeft ? 1.0 : 0.62) : 0
        nextNavGlass.alphaValue = hasNext ? (nearRight ? 1.0 : 0.62) : 0
        backNavGlass.alphaValue = 0.92
    }

    private func fadeNavigationOverlays(visible: Bool) {
        if visible {
            prevNavGlass.isHidden = !session.canStep(-1)
            nextNavGlass.isHidden = !session.canStep(1)
            backNavGlass.isHidden = false
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            prevNavGlass.animator().alphaValue = visible && session.canStep(-1) ? 0.75 : 0
            nextNavGlass.animator().alphaValue = visible && session.canStep(1) ? 0.75 : 0
            backNavGlass.animator().alphaValue = visible ? 0.92 : 0
        } completionHandler: { [weak self] in
            guard let self, self.hoverLocationInCanvas == nil else { return }
            self.prevNavGlass.isHidden = true
            self.nextNavGlass.isHidden = true
            self.backNavGlass.isHidden = true
        }
    }

    // MARK: - Test hooks for hover & click navigation

    var canStepPreviousForTesting: Bool { !prevHotspot.isHidden }
    var canStepNextForTesting: Bool { !nextHotspot.isHidden }
    var nextOverlayAlphaForTesting: CGFloat { nextNavGlass.alphaValue }
    func simulateHoverInCanvasForTesting(at canvasPoint: NSPoint) {
        handlePointerMoved(canvas.convert(canvasPoint, to: nil))
    }
    func clickPreviousOverlayForTesting() { prevPressed() }
    func clickNextOverlayForTesting() { nextPressed() }
    @objc private func playPressed() { _ = togglePlayback() }
    @objc private func seekChanged() {
        player?.seek(to: CMTime(seconds: progress.doubleValue, preferredTimescale: 600),
                     toleranceBefore: .zero, toleranceAfter: .zero)
    }

    /// 视频、音频，以及系统打不开的视频容器。
    ///
    /// 三种都在字幕位置说明自己是什么，而不是让画布去解码一个它读不了的文件：视频播画面，
    /// 音频播声音并显示波形图标，`.mkv/.avi` 这类容器直接说"系统无法直接播放"，双击仍可用
    /// 默认应用打开。
    private func showMedia(item: MediaItem, index: Int) {
        pipeline.suspend()
        filmstrip.setSelection(index); updateFilmstripVisibility()
        canvas.isHidden = false
        guard videoURL != item.url else { return }
        teardownPlayer()
        videoURL = item.url; displayedURL = nil; displayedIndex = nil
        canvas.display(nil, name: item.name)
        showMediaIcon(for: item)
        guard item.isNativelyPlayableVideo || item.kind == .audio else {
            controls.isHidden = true
            notice.stringValue = "系统无法直接播放 .\(item.url.pathExtension) 视频 · 双击可用默认应用打开"
            notice.isHidden = false
            return
        }
        notice.stringValue = item.kind == .audio ? "正在读取音频…" : "正在读取视频…"
        notice.isHidden = false
        let asset = AVURLAsset(url: item.url)
        videoTask = Task { [weak self] in
            do {
                let videoTrack = try await asset.loadTracks(withMediaType: .video).first
                let audioTracks = try await asset.loadTracks(withMediaType: .audio)
                let duration = try await asset.load(.duration).seconds
                var size = CGSize.zero
                if let videoTrack {
                    let natural = try await videoTrack.load(.naturalSize)
                    let transform = try await videoTrack.load(.preferredTransform)
                    let rect = CGRect(origin: .zero, size: natural).applying(transform)
                    size = CGSize(width: abs(rect.width), height: abs(rect.height))
                } else if audioTracks.isEmpty {
                    throw NSError(domain: "PhotoBrowser.Video", code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "此文件没有可播放的音视频轨道，请用默认应用打开"])
                }
                guard !Task.isCancelled, let self, self.videoURL == item.url else { return }
                let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
                player.actionAtItemEnd = .pause
                self.player = player
                self.playerStatus = player.currentItem?.observe(\.status, options: [.new]) { [weak self] item, _ in
                    guard item.status == .failed else { return }
                    DispatchQueue.main.async {
                        guard let self, self.videoURL == (item.asset as? AVURLAsset)?.url else { return }
                        self.notice.stringValue = item.error?.localizedDescription ?? "无法解码，请用默认应用打开"
                        self.notice.isHidden = false
                    }
                }
                if videoTrack != nil {
                    self.mediaIcon.isHidden = true
                    self.canvas.displayVideo(player: player, size: size, url: item.url)
                    self.notice.isHidden = true
                } else {
                    // 音频没有画面：图标和名字留在屏幕上，播放条在下面。
                    self.canvas.display(nil, name: item.name)
                    let length = VideoPosterInfo.durationText(of: duration)
                    self.notice.stringValue = length.isEmpty ? "音频" : "音频 · \(length)"
                    self.notice.isHidden = false
                }
                self.controls.isHidden = false
                self.playButton.isHidden = false; self.progress.isHidden = false
                self.progress.maxValue = duration.isFinite ? max(0, duration) : 0
                self.progress.doubleValue = 0
                self.displayedURL = item.url; self.displayedIndex = index
                self.timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] time in
                    guard let self else { return }
                    self.progress.doubleValue = time.seconds.isFinite ? time.seconds : 0
                    self.updatePlaybackButton()
                }
                self.endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
                    object: player.currentItem, queue: .main) { [weak self] _ in self?.updatePlaybackButton() }
                self.reportStatus()
            } catch {
                guard !Task.isCancelled, let self, self.videoURL == item.url else { return }
                self.notice.stringValue = "无法播放：" + error.localizedDescription
            }
        }
    }

    /// 不是图片也不是可播媒体：显示文件自己的类型图标和一句说明。
    private func showUnsupported(item: MediaItem, index: Int) {
        teardownPlayer()
        pipeline.suspend()
        filmstrip.setSelection(index); updateFilmstripVisibility()
        canvas.isHidden = false
        canvas.display(nil, name: item.name)
        videoURL = item.url
        displayedURL = nil; displayedIndex = nil
        showMediaIcon(for: item)
        notice.stringValue = "不是图片或视频 · 双击可用默认应用打开"
        notice.isHidden = false
        reportStatus()
    }

    private func showMediaIcon(for item: MediaItem) {
        if let icon = MediaIcon.documentIcon(for: item) {
            mediaIcon.image = icon
        } else {
            mediaIcon.image = NSImage(systemSymbolName: MediaIcon.symbolName(for: item),
                                      accessibilityDescription: item.kind.localizedName)
            mediaIcon.contentTintColor = .tertiaryLabelColor
        }
        mediaIcon.isHidden = false
    }

    private func updatePlaybackButton() {
        playButton.image = NSImage(systemSymbolName: (player?.rate ?? 0) > 0 ? "pause.fill" : "play.fill",
                                   accessibilityDescription: "播放/暂停")
    }
    private func teardownPlayer() {
        playerStatus = nil
        videoTask?.cancel(); videoTask = nil; videoURL = nil
        if let timeObserver { player?.removeTimeObserver(timeObserver) }; timeObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }; endObserver = nil
        player?.pause(); player = nil
        playButton.isHidden = true; progress.isHidden = true
        controls.isHidden = true
    }

    func togglePlayback() -> Bool {
        guard let player else { return false }
        if player.rate > 0 { player.pause() }
        else if progress.maxValue > 0, player.currentTime().seconds >= progress.maxValue - 0.05 {
            player.seek(to: .zero) { [weak self, weak player] _ in
                DispatchQueue.main.async { if self?.player === player { player?.play() } }
            }
        } else { player.play() }
        updatePlaybackButton()
        return true
    }

    // MARK: - Filmstrip and resize

    func toggleFilmstrip() {
        filmstripVisible.toggle()
        updateFilmstripVisibility()
    }

    private var filmstripVisible = true
    private var isActive = false

    private func updateFilmstripVisibility() {
        let show = filmstripVisible && !session.items.isEmpty
        filmstrip.hasHorizontalScroller = show
        filmstrip.isHidden = !show
        filmstripHeight.constant = show ? FilmstripView.preferredHeight : 0
        filmstrip.setLoadingAllowed(show && isActive)
    }

    func setThumbnailsAllowed(_ allowed: Bool) {
        isActive = allowed
        thumbnails.setPaused(!allowed)
        if !allowed {
            hoverHideWork?.cancel()
            hoverLocationInCanvas = nil
            prevNavGlass.alphaValue = 0
            nextNavGlass.alphaValue = 0
            backNavGlass.alphaValue = 0
            prevNavGlass.isHidden = true
            nextNavGlass.isHidden = true
            backNavGlass.isHidden = true
            pipeline.suspend(); player?.pause()
            if player == nil { videoTask?.cancel(); videoURL = nil }
        }
        updateFilmstripVisibility()
    }

    private func step(_ delta: Int) {
        session.step(delta)
    }

    private func scheduleResize() {
        resizeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isActive,
                  let kind = self.session.current?.kind, kind == .image || kind == .raw else { return }
            let size = self.previewPixelSize()
            guard size != self.pixels else { return }
            self.pixels = size
            self.showSelection()
        }
        resizeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func previewPixelSize() -> Int {
        let scale = view.window?.backingScaleFactor ?? 2
        let edge = max(canvas.bounds.width, canvas.bounds.height) * scale * canvas.zoom
        return min(8192, max(512, Int(ceil(edge / 256)) * 256))
    }
}

private final class HoverTrackingContainerView: NSView {
    var onMouseMoved: ((NSPoint) -> Void)?
    var onMouseExited: (() -> Void)?
    private var areaRef: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let areaRef { removeTrackingArea(areaRef) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseEnteredAndExited, .mouseMoved, .activeInActiveApp, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        areaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        onMouseMoved?(event.locationInWindow)
    }

    override func mouseMoved(with event: NSEvent) {
        onMouseMoved?(event.locationInWindow)
    }

    override func mouseExited(with event: NSEvent) {
        onMouseExited?()
    }
}
