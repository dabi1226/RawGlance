import AppKit
import AVKit
import PhotoBrowserCore

/// In-window detail for one selection. The browser owns the surrounding
/// toolbar and the transition back to the originating folder view.
final class SinglePhotoViewController: NSViewController {
    private let session: BrowserSession
    let canvas = ImageCanvas(frame: .zero)
    private let controls = controlMaterial()
    private let playButton = NSButton()
    private let progress = PlaybackSlider(frame: .zero)
    private let elapsedTime = NSTextField(labelWithString: "0:00")
    private let totalTime = NSTextField(labelWithString: "0:00")
    private var pendingSeek: UUID?
    private let prevNavGlass = controlMaterial()
    private let nextNavGlass = controlMaterial()
    private let prevHotspot = NSButton()
    private let nextHotspot = NSButton()
    private var hoverHideWork: DispatchWorkItem?
    private var hoverLocationInCanvas: NSPoint?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var videoTask: Task<Void, Never>?
    private var movieIdentifierTask: Task<Void, Never>?
    private let livePhoto: LivePhotoPlayback
    private var videoItem: MediaItem?
    private var videoPoster: CGImage?
    private var player: AVPlayer?
    private var playerStatus: NSKeyValueObservation?
    var playerForTesting: AVPlayer? { player }
    var playbackControlsForTesting: (bar: NSView, button: NSButton, slider: NSSlider,
                                     elapsed: NSTextField, total: NSTextField) {
        (controls, playButton, progress, elapsedTime, totalTime)
    }
    private let notice = NSTextField(labelWithString: "")
    /// 不是图片也不是可播媒体的文件，在大图里显示成它自己的类型图标 + 说明，而不是一句解码失败。
    private let mediaIcon = NSImageView()
    let pipeline = PreviewPipeline()
    private var pixels = 1024
    private var direction = 1
    private var displayedIndex: Int?
    /// The URL of the photo the canvas is actually showing, used for navigation direction and
    /// to tell whether a switch is a real change.
    private var displayedURL: URL?
    private var displayedPhoto: MediaItem?

    func isShowing(_ item: MediaItem) -> Bool {
        displayedPhoto == item && canvas.displayedURL == item.url && canvas.displayedImage != nil
    }

    func clearCachedPreviews() {
        livePhoto.clear()
        loadedRevision = -1
        pipeline.reset(files: [])
        videoPoster = nil
        displayedPhoto = nil
    }
    private var resizeWork: DispatchWorkItem?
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
        self.livePhoto = LivePhotoPlayback(session: session)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Exposed for the standalone test program, which waits for the decoded frame.
    var displayedIndexForTesting: Int? { canvas.displayedImage == nil ? nil : displayedIndex }
    var previewPipeline: PreviewPipeline { pipeline }
    var pipelineStatsForTesting: String {
        "hits=\(pipeline.cacheHits) misses=\(pipeline.cacheMisses) displayed=\(String(describing: displayedIndex)) canvasImage=\(canvas.displayedImage != nil)"
    }

    /// Capture an already decoded frame before the canvas leaves the window.
    /// AVPlayerLayer has no bitmap contents. Use the matching poster rather
    /// than synchronously seeking into a movie, particularly on a network volume.
    func transitionContent(for item: MediaItem) -> (image: CGImage, frame: NSRect)? {
        guard let index = session.selection.first, session.item(at: index) == item,
              item.isDisplayable, !canvas.bounds.isEmpty else { return nil }
        let displayed = isShowing(item) ? canvas.displayedImage : nil
        let poster = videoItem == item ? videoPoster : nil
        guard let image = displayed ?? poster ?? backdropProvider?(index, item) else { return nil }
        if displayed != nil || (videoItem == item && canvas.displayedURL == item.url) {
            return (image, canvas.imageFrame)
        }
        let size = CGSize(width: image.width, height: image.height)
        let fit = min(canvas.bounds.width / size.width, canvas.bounds.height / size.height)
        let width = size.width * fit, height = size.height * fit
        return (image, CGRect(x: canvas.bounds.midX - width / 2, y: canvas.bounds.midY - height / 2,
                              width: width, height: height))
    }

    override func loadView() {
        let container = HoverTrackingContainerView()
        container.onMouseMoved = { [weak self] windowPoint in self?.handlePointerMoved(windowPoint) }
        container.onMouseExited = { [weak self] in self?.handlePointerExited() }
        view = container
        canvas.translatesAutoresizingMaskIntoConstraints = false

        notice.translatesAutoresizingMaskIntoConstraints = false
        notice.alignment = .center
        notice.font = .systemFont(ofSize: 14)
        notice.textColor = .secondaryLabelColor
        notice.isHidden = true
        mediaIcon.translatesAutoresizingMaskIntoConstraints = false
        mediaIcon.imageScaling = .scaleProportionallyUpOrDown
        mediaIcon.isHidden = true
        for subview in [canvas, mediaIcon, notice] { container.addSubview(subview) }
        NSLayoutConstraint.activate([
            canvas.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor),
            canvas.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            canvas.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            mediaIcon.centerXAnchor.constraint(equalTo: canvas.centerXAnchor),
            mediaIcon.centerYAnchor.constraint(equalTo: canvas.centerYAnchor, constant: -24),
            mediaIcon.widthAnchor.constraint(equalToConstant: 96),
            mediaIcon.heightAnchor.constraint(equalToConstant: 96),
            notice.centerXAnchor.constraint(equalTo: canvas.centerXAnchor),
            notice.topAnchor.constraint(equalTo: mediaIcon.bottomAnchor, constant: 16),
            notice.widthAnchor.constraint(lessThanOrEqualTo: canvas.widthAnchor, multiplier: 0.8)
        ])
        buildNavigationOverlays(in: container)
        // In short windows the transparent edge navigation areas can extend
        // down to the transport. The visible controls must win hit testing.
        buildControls(in: container)
        livePhoto.install(in: container, above: canvas)
        canvas.onPlayback = { [weak self] in self?.handleSpace() }
        canvas.onExit = { [weak self] in self?.onExitPreview?() }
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
        canvas.onZoomChanged = { [weak self] in
            guard let self, self.isActive else { return }
            self.refreshLivePhotoAvailability()
            self.reportStatus()
            self.scheduleResize()
        }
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

    // MARK: - Showing the selection

    func stopLivePhotoPlayback() { livePhoto.stop() }

    func stopMediaPlayback() {
        stopLivePhotoPlayback()
        pendingSeek = nil
        player?.pause()
        updatePlaybackButton()
    }

    func handleSpace() {
        // Loading a video is asynchronous. Space during the read must not close
        // the detail just because AVPlayer has not been installed yet.
        if let item = session.current, item.isNativelyPlayableVideo || item.kind == .audio {
            _ = togglePlayback()
        } else {
            onExitPreview?()
        }
    }

    func refreshLivePhotoAvailability() {
        guard isActive, canvas.zoom == 1, let item = session.current, isShowing(item) else {
            livePhoto.update(nil)
            return
        }
        livePhoto.update(item)
    }

    func showSelection(reuseImage: Bool = false) {
        refreshLivePhotoAvailability()
        // The row index is not the identity of the shown photo: a re-sort can move the selected
        // entry, so everything here works from the selected item and its URL.
        guard let index = session.selection.first, let item = session.item(at: index), !item.isDirectory else {
            teardownPlayer()
            canvas.display(nil)
            displayedIndex = nil
            displayedURL = nil
            pipeline.suspend()
            notice.isHidden = true
            mediaIcon.isHidden = true
            loadedRevision = -1
            refreshNavigationOverlays()
            onItemShown?(nil)
            return
        }
        // The pipeline can only answer for indices it was told about, so hand it the listing
        // before asking it for anything. Without this every selection was an immediate miss.
        updateFiles()
        // A new selection already carries its row. An old displayed row is safe for
        // prefetch direction only while it still refers to the same file after sorting.
        if let previous = displayedIndex, previous != index, let url = displayedURL,
           session.item(at: previous)?.url == url {
            direction = previous < index ? 1 : -1
        }
        if item.isPlayable {
            showMedia(item: item, index: index)
            refreshNavigationOverlays()
            onItemShown?(item)
            return
        }
        if item.kind == .other {
            showUnsupported(item: item)
            refreshNavigationOverlays()
            onItemShown?(item)
            return
        }
        teardownPlayer()
        controls.isHidden = true
        canvas.isHidden = false
        mediaIcon.isHidden = true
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
                displayedPhoto = item
                canvas.display(backdrop, name: item.name, resetTransform: changed, url: item.url)
                reportStatus()
            } else {
                // Loading belongs to the selected file. Never relabel the previous picture.
                if !isShowing(item) {
                    canvas.display(nil, name: item.name)
                    displayedIndex = nil
                    notice.stringValue = L("正在读取原图…")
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
    }

    private func present(_ preview: DecodedPreview, index: Int) {
        guard loadedRevision == session.listingRevision,
              let item = session.item(at: index), item == session.current else { return }
        // 已解码的当前帧可以直接呈现。只有活动视图才向缓存发布拍摄信息。
        if isActive, let metadata = preview.metadata { session.mergeMetadata(metadata, for: item) }
        notice.isHidden = true
        // Published only once the pixels are actually on screen: the canvas is the source of
        // truth for "this photo is being shown", not the selection. A different photo resets
        // the zoom so browsing stays predictable.
        let changed = displayedURL != item.url
        displayedIndex = index
        displayedURL = item.url
        displayedPhoto = item
        canvas.display(preview.image, name: item.name, resetTransform: changed, url: item.url)
        onItemShown?(item)
        reportStatus()
    }

    private func reportStatus() {
        onStatus?(String(format: "%.0f%%", Double(canvas.zoom * 100)))
    }

    // MARK: - Video and audio

    private func buildControls(in container: NSView) {
        controls.translatesAutoresizingMaskIntoConstraints = false
        controls.cornerRadius = 24
        let bar = NSView()
        for view in [playButton, elapsedTime, progress, totalTime] {
            view.translatesAutoresizingMaskIntoConstraints = false
            bar.addSubview(view)
        }
        playButton.title = ""
        playButton.isBordered = false
        playButton.imagePosition = .imageOnly
        playButton.contentTintColor = .labelColor
        playButton.toolTip = L("播放/暂停")
        playButton.setAccessibilityLabel(L("播放/暂停"))
        updatePlaybackButton()
        playButton.target = self; playButton.action = #selector(playPressed)
        for label in [elapsedTime, totalTime] {
            label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            label.textColor = .labelColor
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        elapsedTime.alignment = .right
        progress.controlSize = .large
        progress.minValue = 0
        progress.isContinuous = true
        progress.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        progress.setContentHuggingPriority(.defaultLow, for: .horizontal)
        progress.setAccessibilityLabel(L("时长"))
        progress.target = self; progress.action = #selector(seekChanged)
        controls.contentView = bar
        container.addSubview(controls)

        let proportional = controls.widthAnchor.constraint(equalTo: canvas.widthAnchor, multiplier: 0.72)
        proportional.priority = .defaultHigh
        let comfortable = controls.widthAnchor.constraint(greaterThanOrEqualToConstant: 420)
        comfortable.priority = .init(800)
        let contained = controls.widthAnchor.constraint(lessThanOrEqualTo: canvas.widthAnchor, constant: -32)
        contained.priority = .init(999)
        NSLayoutConstraint.activate([
            proportional, comfortable, contained,
            controls.widthAnchor.constraint(lessThanOrEqualToConstant: 860),
            controls.centerXAnchor.constraint(equalTo: canvas.centerXAnchor),
            controls.bottomAnchor.constraint(equalTo: canvas.bottomAnchor, constant: -16),
            bar.heightAnchor.constraint(equalToConstant: 48),
            playButton.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 6),
            playButton.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            playButton.widthAnchor.constraint(equalToConstant: 40),
            playButton.heightAnchor.constraint(equalToConstant: 40),
            elapsedTime.leadingAnchor.constraint(equalTo: playButton.trailingAnchor, constant: 4),
            elapsedTime.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            elapsedTime.widthAnchor.constraint(equalTo: totalTime.widthAnchor),
            progress.leadingAnchor.constraint(equalTo: elapsedTime.trailingAnchor, constant: 12),
            progress.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            progress.heightAnchor.constraint(equalToConstant: 32),
            totalTime.leadingAnchor.constraint(equalTo: progress.trailingAnchor, constant: 12),
            totalTime.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            totalTime.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -18)
        ])
        controls.isHidden = true
    }

    // MARK: - 左右悬停翻页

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

        func buildCircleChevron(_ glass: any ControlMaterial, symbol: String, label: String, action: Selector) {
            glass.translatesAutoresizingMaskIntoConstraints = false
            glass.cornerRadius = 22
            glass.enableInteractionFeedback()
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

        buildCircleChevron(prevNavGlass, symbol: "chevron.left", label: L("上一张"), action: #selector(prevPressed))
        buildCircleChevron(nextNavGlass, symbol: "chevron.right", label: L("下一张"), action: #selector(nextPressed))
        configureHotspot(prevHotspot, action: #selector(prevPressed), label: L("上一张"))
        configureHotspot(nextHotspot, action: #selector(nextPressed), label: L("下一张"))

        for overlay in [prevHotspot, nextHotspot, prevNavGlass, nextNavGlass] {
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
            nextHotspot.heightAnchor.constraint(equalToConstant: 220)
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
            return
        }
        let nearLeft = point.x <= max(110, canvas.bounds.width * 0.25)
        let nearRight = point.x >= min(canvas.bounds.width - 110, canvas.bounds.width * 0.75)
        prevNavGlass.isHidden = !hasPrev
        nextNavGlass.isHidden = !hasNext
        prevNavGlass.alphaValue = hasPrev ? (nearLeft ? 1.0 : 0.62) : 0
        nextNavGlass.alphaValue = hasNext ? (nearRight ? 1.0 : 0.62) : 0
    }

    private func fadeNavigationOverlays(visible: Bool) {
        if visible {
            prevNavGlass.isHidden = !session.canStep(-1)
            nextNavGlass.isHidden = !session.canStep(1)
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            prevNavGlass.animator().alphaValue = visible && session.canStep(-1) ? 0.75 : 0
            nextNavGlass.animator().alphaValue = visible && session.canStep(1) ? 0.75 : 0
        } completionHandler: { [weak self] in
            guard let self, self.hoverLocationInCanvas == nil else { return }
            self.prevNavGlass.isHidden = true
            self.nextNavGlass.isHidden = true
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
        guard let player, progress.isEnabled else { return }
        showElapsedTime(progress.doubleValue)
        guard !progress.isScrubbing else { return }
        let token = UUID()
        pendingSeek = token
        player.seek(to: CMTime(seconds: progress.doubleValue, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.pendingSeek == token else { return }
                self.pendingSeek = nil
            }
        }
    }

    private func showElapsedTime(_ seconds: Double) {
        let text = progress.isEnabled && seconds >= progress.maxValue
            ? totalTime.stringValue : VideoPosterInfo.durationText(of: seconds.rounded(.down))
        elapsedTime.stringValue = text.isEmpty ? "0:00" : text
        progress.setAccessibilityValueDescription(elapsedTime.stringValue + " / " + totalTime.stringValue)
    }

    /// 播放当前文件。仍在加载时可用已缓存的海报衔接打开动画。
    private func showMedia(item: MediaItem, index: Int) {
        pipeline.suspend()
        canvas.isHidden = false
        guard videoItem != item else { return }
        teardownPlayer()
        videoItem = item
        displayedURL = nil; displayedIndex = nil; displayedPhoto = nil
        videoPoster = item.isNativelyPlayableVideo ? backdropProvider?(index, item) : nil
        canvas.display(videoPoster, name: item.name, url: item.url)
        if videoPoster == nil { showMediaIcon(for: item) }
        else { mediaIcon.isHidden = true }
        guard item.isNativelyPlayableVideo || item.kind == .audio else {
            controls.isHidden = true
            notice.stringValue = L("无法播放 .%@ 视频", item.url.pathExtension)
            notice.isHidden = false
            return
        }
        notice.stringValue = item.kind == .audio ? L("正在读取音频…") : L("正在读取视频…")
        notice.isHidden = videoPoster != nil
        let asset = AVURLAsset(url: item.url)
        // 只复用用户已打开的 MOV，绝不为识别实况而遍历视频文件。
        if item.url.pathExtension.lowercased() == "mov", session.metadata(for: item)?.liveID == nil {
            movieIdentifierTask = Task { [weak self] in
                guard let id = try? await LivePhotoPair.movieIdentifier(asset),
                      !Task.isCancelled, let self, self.isActive,
                      self.videoItem == item, self.session.current == item else { return }
                self.session.mergeMetadata(PhotoMetadata(liveID: id), for: item)
            }
        }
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
                        userInfo: [NSLocalizedDescriptionKey: L("此文件没有可播放的音视频轨道，请用默认应用打开")])
                }
                guard !Task.isCancelled, let self, self.videoItem == item else { return }
                let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
                player.actionAtItemEnd = .pause
                self.player = player
                self.playerStatus = player.currentItem?.observe(\.status, options: [.new]) { [weak self] item, _ in
                    guard item.status == .failed else { return }
                    DispatchQueue.main.async {
                        guard let self, self.player?.currentItem === item else { return }
                        self.notice.stringValue = item.error?.localizedDescription ?? L("无法解码，请用默认应用打开")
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
                    self.notice.stringValue = length.isEmpty ? L("音频") : L("音频 · %@", length)
                    self.notice.isHidden = false
                }
                self.controls.isHidden = false
                self.progress.isEnabled = duration.isFinite && duration > 0
                self.progress.maxValue = self.progress.isEnabled ? duration : 1
                self.progress.doubleValue = 0
                self.totalTime.stringValue = self.progress.isEnabled ? VideoPosterInfo.durationText(of: duration) : "–:––"
                self.showElapsedTime(0)
                self.updatePlaybackButton()
                self.displayedURL = item.url; self.displayedIndex = index
                self.timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self, weak player] time in
                    guard let self, let player, self.player === player else { return }
                    self.updatePlaybackButton()
                    guard !self.progress.isScrubbing, self.pendingSeek == nil, time.seconds.isFinite else { return }
                    if self.progress.isEnabled { self.progress.doubleValue = time.seconds }
                    self.showElapsedTime(time.seconds)
                }
                self.endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
                    object: player.currentItem, queue: .main) { [weak self, weak player] _ in
                    guard let self, let player, self.player === player else { return }
                    self.updatePlaybackButton()
                    guard !self.progress.isScrubbing, self.pendingSeek == nil, self.progress.isEnabled else { return }
                    self.progress.doubleValue = self.progress.maxValue
                    self.showElapsedTime(self.progress.maxValue)
                }
                self.reportStatus()
            } catch {
                guard !Task.isCancelled, let self, self.videoItem == item else { return }
                self.notice.stringValue = L("无法播放：") + error.localizedDescription
            }
        }
    }

    /// 不是图片也不是可播媒体：显示文件自己的类型图标和一句说明。
    private func showUnsupported(item: MediaItem) {
        teardownPlayer()
        pipeline.suspend()
        canvas.isHidden = false
        canvas.display(nil, name: item.name)
        displayedURL = nil; displayedIndex = nil
        showMediaIcon(for: item)
        notice.stringValue = L("不支持预览此文件")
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
                                   accessibilityDescription: L("播放/暂停"))?
            .withSymbolConfiguration(.init(pointSize: 19, weight: .medium))
    }
    private func teardownPlayer() {
        movieIdentifierTask?.cancel(); movieIdentifierTask = nil
        playerStatus = nil
        videoTask?.cancel(); videoTask = nil
        videoItem = nil; videoPoster = nil
        if let timeObserver { player?.removeTimeObserver(timeObserver) }; timeObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }; endObserver = nil
        player?.pause(); player = nil
        pendingSeek = nil
        controls.isHidden = true
    }

    func togglePlayback() -> Bool {
        guard let player else { return false }
        if player.rate > 0 { player.pause() }
        else if progress.isEnabled, player.currentTime().seconds >= progress.maxValue - 0.05 {
            let token = UUID()
            pendingSeek = token
            player.seek(to: .zero) { [weak self, weak player] finished in
                DispatchQueue.main.async {
                    guard let self, self.pendingSeek == token, self.player === player else { return }
                    self.pendingSeek = nil
                    if finished { player?.play() }
                }
            }
        } else { player.play() }
        updatePlaybackButton()
        return true
    }

    // MARK: - Visibility and resize

    private var isActive = false

    func setThumbnailsAllowed(_ allowed: Bool) {
        guard isActive != allowed else { return }
        isActive = allowed
        guard !allowed else { return }
        resizeWork?.cancel(); resizeWork = nil
        hoverHideWork?.cancel(); hoverHideWork = nil
        hoverLocationInCanvas = nil
        prevNavGlass.alphaValue = 0
        nextNavGlass.alphaValue = 0
        prevNavGlass.isHidden = true
        nextNavGlass.isHidden = true
        livePhoto.clear()
        teardownPlayer()
        pipeline.suspend()
        canvas.display(nil)
        displayedPhoto = nil
        displayedURL = nil
        displayedIndex = nil
    }

    private func step(_ delta: Int) {
        session.step(delta)
    }

    private func scheduleResize() {
        guard isActive else { return }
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

/// Track the native thumb and show the target time while dragging. Submit one
/// precise seek on release, avoiding a queue of random reads on network volumes.
private final class PlaybackSlider: NSSlider {
    private(set) var isScrubbing = false

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isScrubbing = true
        super.mouseDown(with: event)
        isScrubbing = false
        sendAction(action, to: target)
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
