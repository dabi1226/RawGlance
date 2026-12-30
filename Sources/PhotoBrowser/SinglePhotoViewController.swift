import AppKit
import AVKit
import PhotoBrowserCore

/// The sound glyphs have different optical insets. Keep the hit area and
/// the end of the slider fixed when switching between the two symbols.
private final class PlaybackMuteButton: NSButton {
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets() }
}

/// In-window detail for one selection. The browser owns the surrounding
/// toolbar and the transition back to the originating folder view.
final class SinglePhotoViewController: NSViewController {
    private let session: BrowserSession
    let canvas = ImageCanvas(frame: .zero)
    let pager = PhotoPager(frame: .zero)
    private var pageItem: MediaItem?
    private let controls = controlMaterial()
    private lazy var playbackWidth = controls.widthAnchor.constraint(equalToConstant: 420)
    private let playButton = NSButton()
    private let muteButton = PlaybackMuteButton()
    private lazy var muteWidth = muteButton.widthAnchor.constraint(equalToConstant: 0)
    private let seekSpinner = NSProgressIndicator()
    private let progress = PlaybackSlider(frame: .zero)
    private let elapsedTime = NSTextField(labelWithString: "0:00")
    private let totalTime = NSTextField(labelWithString: "0:00")
    private var pendingSeek: UUID?
    private var videoScrub: VideoScrubber?
    private var hasVideoTrack = false
    private(set) var seekCountForTesting = 0
    private let prevNavGlass = controlMaterial()
    private let nextNavGlass = controlMaterial()
    private let prevHotspot = NavigationHotspot()
    private let nextHotspot = NavigationHotspot()
    private var hoverHideWork: DispatchWorkItem?
    private var hoverLocationInCanvas: NSPoint?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var videoTask: Task<Void, Never>?
    private var videoMemoryPressure = MemoryPressureLevel.normal
    private var videoSource: VideoAssetSource?
    private var videoAsset: AVURLAsset? { videoSource?.asset }
    private var loadDeadline: DispatchWorkItem?
    private var observedTime: Double = 0
    private var previewTolerance: CMTime?
    private var playButtonShowsPause: Bool?
    private static let retiringPlayers = DispatchQueue(label: "RawGlance.retirePlayers", qos: .utility)
    private var movieIdentifierTask: Task<Void, Never>?
    private let livePhoto: LivePhotoPlayback
    var isPlayingLivePhoto: Bool { livePhoto.hasPlaybackSurface }
    private var videoItem: MediaItem?
    private var failedPlayback: MediaItem?
    private var retryOnReload = false
    private var videoPoster: CGImage?
    private var player: AVPlayer?
    private var playerStatus: NSKeyValueObservation?
    var playerForTesting: AVPlayer? { player }
    var playbackControlsForTesting: (bar: NSView, button: NSButton, mute: NSButton, slider: NSSlider,
                                     elapsed: NSTextField, total: NSTextField) {
        (controls, playButton, muteButton, progress, elapsedTime, totalTime)
    }
    private let notice = NSTextField(labelWithString: "")
    var visibleNoticeForTesting: String? { notice.isHidden ? nil : notice.stringValue }
    /// 不是图片也不是可播媒体的文件，在大图里显示成它自己的类型图标 + 说明，而不是一句解码失败。
    private let mediaIcon = NSImageView()
    let pipeline: PreviewPipeline
    private var pixels = 1024
    private var direction = 1
    private var displayedIndex: Int?
    /// The URL of the photo the canvas is actually showing, used for navigation direction and
    /// to tell whether a switch is a real change.
    private var displayedURL: URL?
    private var displayedPhoto: MediaItem?
    private var sampledTIFF: MediaItem?
    private var pendingArrival: MediaItem?

    func isShowing(_ item: MediaItem) -> Bool {
        displayedPhoto == item && canvas.displayedURL == item.url && canvas.displayedImage != nil
    }

    func clearCachedPreviews() {
        canvas.cancelScrolling()
        discardDetail()
        livePhoto.clear()
        loadedRevision = -1
        pipeline.reset(files: [])
        videoPoster = nil
        displayedPhoto = nil
    }
    private var resizeWork: DispatchWorkItem?
    private let detailQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "RawGlance.DNG.focus"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        return queue
    }()
    private var detailWork: BlockOperation?
    private var detailTarget: CGRect?
    var onStatus: ((String) -> Void)?
    /// Set by the shell for context-menu and drag actions.
    weak var browser: BrowserController?
    var onItemShown: ((MediaItem?) -> Void)?
    /// 退出大图预览返回缩略图墙或列表（空格 / Esc / 左上角返回按钮共用）。
    var onExitPreview: (() -> Void)?
    /// 从网格或共享缩略图内存池取已解码的 1536px 图像做 0ms 垫底，原图后台解完无感替换。
    var backdropProvider: ((Int, MediaItem) -> CGImage?)?
    var openingBackdrop: (item: MediaItem, image: CGImage)?

    private func backdrop(at index: Int, for item: MediaItem) -> CGImage? {
        if let openingBackdrop, openingBackdrop.item == item { return openingBackdrop.image }
        return backdropProvider?(index, item)
    }

    init(session: BrowserSession, pipeline: PreviewPipeline = PreviewPipeline()) {
        self.session = session
        self.pipeline = pipeline
        self.livePhoto = LivePhotoPlayback(session: session)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        detailWork?.cancel()
        loadDeadline?.cancel()
        videoTask?.cancel()
        videoSource?.cancelLoading()
        movieIdentifierTask?.cancel()
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
    }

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
        container.addSubview(pager)
        pager.translatesAutoresizingMaskIntoConstraints = false
        canvas.pager = pager
        pager.page = { [weak self] delta in self?.page(delta) }
        pager.turn = { [weak self] delta in self?.step(delta) }
        canvas.translatesAutoresizingMaskIntoConstraints = false

        notice.translatesAutoresizingMaskIntoConstraints = false
        notice.alignment = .center
        notice.maximumNumberOfLines = 3
        notice.lineBreakMode = .byWordWrapping
        notice.font = .systemFont(ofSize: 14)
        notice.textColor = .secondaryLabelColor
        notice.isHidden = true
        mediaIcon.translatesAutoresizingMaskIntoConstraints = false
        mediaIcon.imageScaling = .scaleProportionallyUpOrDown
        mediaIcon.isHidden = true
        for subview in [canvas, mediaIcon, notice] { pager.addSubview(subview) }
        NSLayoutConstraint.activate([
            pager.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor),
            pager.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            pager.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            pager.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            canvas.topAnchor.constraint(equalTo: pager.topAnchor),
            canvas.leadingAnchor.constraint(equalTo: pager.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: pager.trailingAnchor),
            canvas.bottomAnchor.constraint(equalTo: pager.bottomAnchor),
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
        livePhoto.install(in: pager, above: canvas)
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
        canvas.onResize = { [weak self] in
            guard let self else { return }
            if !self.controls.isHidden { self.updatePlaybackWidth() }
            self.scheduleResize()
        }
        canvas.onZoomChanged = { [weak self] in
            guard let self, self.isActive else { return }
            self.refreshLivePhotoAvailability()
            self.refreshNavigationOverlays()
            self.scheduleResize()
            if self.canvas.detailSource != nil { self.updateDetail() }
            if !self.canvas.isMagnifying { self.reportStatus() }
        }
        canvas.onMagnificationChanged = { [weak self] in self?.scheduleZoomStatus() }
        canvas.onDetailChanged = { [weak self] in self?.updateDetail() }
        pipeline.onReady = { [weak self] index, preview in
            guard let self else { return }
            guard let item = self.session.item(at: index),
                  item.url == self.session.current?.url else { return }
            self.present(preview, index: index)
        }
        pipeline.onPrefetchReady = { [weak self] index, preview in
            guard let self, self.isActive, self.loadedRevision == self.session.listingRevision,
                  let item = self.session.item(at: index) else { return }
            self.pager.upgrade(item, image: preview.image)
        }
        pipeline.onFailure = { [weak self] index, message in
            guard let self, self.session.selection.contains(index) else { return }
            self.pendingArrival = nil
            self.notice.stringValue = message
            self.notice.isHidden = false
        }
    }

    // MARK: - Showing the selection

    /// Resolve once per direction, never once per movement. This path cannot
    /// issue a read, publish metadata, start a movie or change the selection.
    private func page(_ delta: Int) -> PhotoPager.Page? {
        guard isActive, loadedRevision == session.listingRevision, pageItem == session.current,
              let index = delta == 0 ? session.selection.first : session.adjacentItem(delta),
              let item = session.item(at: index) else { return nil }
        let current = isShowing(item) ? canvas.displayedImage : (videoItem == item ? videoPoster : nil)
        let image = current ?? pipeline.cachedPreview(index: index, pixels: previewPixelSize(zoom: 1))?.image
            ?? backdropProvider?(index, item)
        return .init(item: item, image: image)
    }

    func pauseForMiniaturization() {
        livePhoto.stop()
        videoScrub?.resumeRate = 0
        player?.pause()
        updatePlaybackButton()
    }

    func stopMediaPlayback() {
        // The window can be reopened. Keep its visible frame and paused playback
        // position, but discard speculative reads and unfinished media loads.
        canvas.cancelScrolling()
        videoScrub?.resumeRate = 0
        cancelTimeline()
        videoScrub?.invalidate()
        videoScrub = nil
        isActive = false
        discardDetail()
        pendingArrival = nil
        resizeWork?.cancel()
        resizeWork = nil
        hoverHideWork?.cancel()
        hoverHideWork = nil
        hoverLocationInCanvas = nil
        livePhoto.clear()
        pipeline.suspend()
        movieIdentifierTask?.cancel()
        movieIdentifierTask = nil
        // A retained remote player can continue buffering after the window closes.
        if player == nil || videoItem?.url.isSSHLibrary == true { teardownPlayer() }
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

    func revealAfterRemoval() {
        guard isActive, let item = session.current, item.isPhoto else { return }
        if isShowing(item) { canvas.revealAfterRemoval() }
        else { pendingArrival = item }
    }

    func showSelection() {
        if pageItem != session.current || loadedRevision != session.listingRevision {
            canvas.cancelScrolling()
            discardDetail()
            pageItem = session.current
        }
        if pendingArrival != session.current { pendingArrival = nil }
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
        // 翻图会复位缩放。第一笔读取就按新照片的适应尺寸请求，不能沿用上张 8 倍放大的预算。
        let sameFrame = isShowing(item)
        if !sameFrame { pixels = previewPixelSize(zoom: 1) }
        if let preview = pipeline.select(index: index, pixels: pixels, direction: direction,
                                         prefetchNeighbors: !sameFrame || canvas.zoom == 1) {
            present(preview, index: index)
        } else if sameFrame {
            // 放大、调整窗口和重排期间保留已经显示的清晰像素，直到新图到达。
            displayedIndex = index
            if let failure = pipeline.failure(index: index, pixels: pixels) {
                notice.stringValue = failure
                notice.isHidden = false
            }
        } else if let backdrop = backdrop(at: index, for: item), pipeline.failure(index: index, pixels: pixels) == nil {
            displayedIndex = index
            displayedURL = item.url
            displayedPhoto = item
            canvas.display(backdrop, name: item.name, url: item.url)
        } else {
            // Loading belongs to the selected file. Never relabel the previous picture.
            displayedIndex = nil
            displayedURL = nil
            displayedPhoto = nil
            canvas.display(nil, name: item.name)
            notice.stringValue = pipeline.failure(index: index, pixels: pixels) ?? L("正在读取原图…")
            notice.isHidden = false
        }
        refreshNavigationOverlays()
        onItemShown?(item)
    }

    /// Keeps the preview pipeline in step with the current listing.
    private var loadedRevision = -1
    private var loadedVolume: VolumeKind = .unknown

    func updateFiles() {
        guard loadedRevision != session.listingRevision || loadedVolume != session.volume else { return }
        loadedRevision = session.listingRevision
        loadedVolume = session.volume
        pipeline.reset(items: session.items, displayable: session.displayableIndices, volume: loadedVolume)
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
        let changed = displayedPhoto != item
        displayedIndex = index
        displayedURL = item.url
        displayedPhoto = item
        sampledTIFF = preview.isQuick && loadedVolume == .network &&
            ["tif", "tiff"].contains(item.url.pathExtension.lowercased()) ? item : nil
        canvas.display(preview.image, name: item.name, resetTransform: changed, url: item.url,
                       sourcePixelSize: preview.sourcePixelSize, detail: preview.detail)
        if pendingArrival == item {
            pendingArrival = nil
            canvas.revealAfterRemoval()
        }
        onItemShown?(item)
    }

    func discardDetail() {
        detailWork?.cancel()
        detailWork = nil
        detailTarget = nil
        if canvas.detailPixels != nil {
            canvas.showDetail(nil)
            if isActive { reportStatus() }
        }
    }

    /// One decoded patch per window, aligned to the source while panning. Never seek
    /// across a network file for intermediate positions during a pinch or fling.
    func updateDetail() {
        guard isActive, let source = canvas.detailSource, let item = displayedPhoto,
              item == session.current, loadedRevision == session.listingRevision, isShowing(item),
              browser?.memoryPressureLevel.allowsPrefetch != false,
              let visible = canvas.visibleDetailPixels, let region = source.region(around: visible) else {
            detailWork?.cancel()
            detailWork = nil
            detailTarget = nil
            if !canvas.isMagnifying { discardDetail() }
            return
        }
        guard detailTarget != region else { return }
        detailWork?.cancel()
        detailWork = nil
        detailTarget = region
        guard canvas.detailPixels != region else { return }
        let revision = loadedRevision
        let operation = BlockOperation()
        detailWork = operation
        operation.addExecutionBlock { [weak self, weak operation] in
            guard let operation, !operation.isCancelled else { return }
            let patch = autoreleasepool { try? source.read(item, around: visible) { !operation.isCancelled } }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.detailWork === operation, !operation.isCancelled,
                      self.isActive, self.canvas.detailSource === source, self.detailTarget == region,
                      self.session.listingRevision == revision, self.session.current == item, self.isShowing(item)
                else { return }
                self.detailWork = nil
                self.canvas.showDetail(patch)
                self.reportStatus()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self, weak operation] in
            guard let self, let operation, !operation.isCancelled, self.detailWork === operation else { return }
            self.detailQueue.addOperation(operation)
        }
    }

    private var zoomStatusPending = false
    private func scheduleZoomStatus() {
        guard isActive, !zoomStatusPending else { return }
        zoomStatusPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.zoomStatusPending = false
            if self.isActive, self.canvas.isMagnifying { self.reportStatus() }
        }
    }

    private func reportStatus() {
        guard canvas.zoom > 1 else { onStatus?(""); return }
        let fit = String(format: "%.2f×", canvas.zoom)
        guard let image = canvas.displayedImage else { onStatus?(fit); return }
        let preview = "\(image.width)×\(image.height)"
        if let source = canvas.sourcePixelSize, let pixelZoom = canvas.pixelZoom, pixelZoom > 0 {
            let ratio = String(format: "%.0f%%", 100 * canvas.zoom / pixelZoom)
            let original = "\(Int(source.width))×\(Int(source.height))"
            if let sampledTIFF, sampledTIFF == displayedPhoto {
                onStatus?(L("原图 %@（%@） · 网络取样 %@ px", ratio, original, preview))
            } else if let patch = canvas.detailPixels, let visible = canvas.visibleDetailPixels,
               patch.contains(CGPoint(x: visible.midX, y: visible.midY)) {
                onStatus?(L("原图 %@（%@） · 局部原始像素 %@ px", ratio, original, "\(Int(patch.width))×\(Int(patch.height))"))
            } else {
                onStatus?(L("原图 %@（%@） · 预览 %@ px", ratio, original, preview))
            }
        } else {
            onStatus?(L("适应窗口 %@ · 预览 %@ px", fit, preview))
        }
    }

    // MARK: - Video and audio

    private func buildControls(in container: NSView) {
        controls.translatesAutoresizingMaskIntoConstraints = false
        controls.cornerRadius = 24
        let bar = NSView()
        for view in [playButton, elapsedTime, progress, totalTime, muteButton, seekSpinner] {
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
        muteButton.title = ""
        muteButton.isBordered = false
        muteButton.imagePosition = .imageOnly
        muteButton.contentTintColor = .labelColor
        muteButton.isHidden = true
        muteButton.target = self
        muteButton.action = #selector(mutePressed)
        seekSpinner.style = .spinning
        seekSpinner.controlSize = .small
        seekSpinner.isDisplayedWhenStopped = false
        seekSpinner.setAccessibilityLabel(L("正在读取视频…"))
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

        NSLayoutConstraint.activate([
            playbackWidth,
            controls.centerXAnchor.constraint(equalTo: canvas.centerXAnchor),
            controls.bottomAnchor.constraint(equalTo: canvas.bottomAnchor, constant: -16),
            bar.heightAnchor.constraint(equalToConstant: 48),
            playButton.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 6),
            playButton.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            playButton.widthAnchor.constraint(equalToConstant: 40),
            playButton.heightAnchor.constraint(equalToConstant: 40),
            seekSpinner.centerXAnchor.constraint(equalTo: playButton.centerXAnchor),
            seekSpinner.centerYAnchor.constraint(equalTo: playButton.centerYAnchor),
            elapsedTime.leadingAnchor.constraint(equalTo: playButton.trailingAnchor, constant: 4),
            elapsedTime.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            elapsedTime.widthAnchor.constraint(equalTo: totalTime.widthAnchor),
            progress.leadingAnchor.constraint(equalTo: elapsedTime.trailingAnchor, constant: 12),
            progress.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            progress.heightAnchor.constraint(equalToConstant: 32),
            totalTime.leadingAnchor.constraint(equalTo: progress.trailingAnchor, constant: 12),
            totalTime.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            totalTime.trailingAnchor.constraint(equalTo: muteButton.leadingAnchor, constant: -6),
            muteButton.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            muteButton.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -6),
            muteButton.heightAnchor.constraint(equalToConstant: 40),
            muteWidth
        ])
        controls.isHidden = true
    }

    /// 播放条只跟随已排好的画布。比例约束与 860 点上限一起求解时，
    /// 即使播放条隐藏，AppKit 也可能把窗口压到 860 / 0.72 加侧栏的宽度。
    private func updatePlaybackWidth() {
        let width = canvas.bounds.width
        guard width >= 320 else { return } // 视图装卸期间画布可能尚未取得分栏的最小宽度
        let target = min(860, width - 32, max(420, width * 0.72))
        if playbackWidth.constant != target { playbackWidth.constant = target }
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
        let magnified = canvas.zoom > 1
        prevHotspot.isHidden = !hasPrev || magnified
        nextHotspot.isHidden = !hasNext || magnified
        prevHotspot.acceptsClick = hoverLocationInCanvas != nil
        nextHotspot.acceptsClick = hoverLocationInCanvas != nil
        guard !magnified, let point = hoverLocationInCanvas, canvas.bounds.width > 0 else {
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
        prevHotspot.acceptsClick = visible
        nextHotspot.acceptsClick = visible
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

    @objc private func mutePressed() {
        guard isActive, hasVideoTrack, let player, muteButton.isEnabled else { return }
        player.isMuted.toggle()
        updateMuteButton()
    }

    private func updateMuteButton() {
        guard let player else { return }
        let title = muteButton.isEnabled ? (player.isMuted ? L("解除静音") : L("静音")) : L("无音轨")
        let symbol = player.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill"
        muteButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)?
            .withSymbolConfiguration(.init(pointSize: 16, weight: .medium))
        muteButton.toolTip = title
        muteButton.setAccessibilityLabel(title)
    }

    var isScrubbingTimeline: Bool { progress.isScrubbing }
    var videoScrubActiveForTesting: Bool { videoScrub != nil }
    var isWaitingForSeekForTesting: Bool { videoScrub?.isWaiting == true }

    func timelineContains(_ point: NSPoint) -> Bool {
        !controls.isHidden && progress.bounds.contains(progress.convert(point, from: nil))
    }

    func cancelTimeline() {
        guard progress.cancelTouch() else { return }
        if let videoScrub, !videoScrub.ending {
            progress.doubleValue = videoScrub.origin
            videoScrub.finish(at: videoScrub.origin, cancelling: true)
        } else if pendingSeek == nil, videoScrub == nil, !hasVideoTrack || player?.rate != 0 {
            progress.doubleValue = observedTime
        }
        showElapsedTime(progress.doubleValue)
    }

    func scrollTimeline(_ event: NSEvent) {
        guard isActive, let player, !controls.isHidden, progress.isEnabled,
              event.momentumPhase.isEmpty else { return }
        if event.phase.contains(.began), hasVideoTrack, videoScrub == nil, player.rate > 0 {
            progress.doubleValue = observedTime
        }
        switch progress.scrub(event) {
        case .preview, .release: seekChanged()
        case .cancel: cancelTimeline()
        case .none: break
        }
    }

    @objc private func seekChanged() {
        guard let player, progress.isEnabled, !progress.discardingMouse else { return }
        showElapsedTime(progress.doubleValue)
        if hasVideoTrack {
            followVideo(player, to: progress.doubleValue)
            if !progress.isScrubbing { videoScrub?.finish(at: progress.doubleValue) }
            return
        }
        guard !progress.isScrubbing else { return }
        // Audio retains one precise seek on release.
        let token = UUID()
        pendingSeek = token
        seekCountForTesting += 1
        let seconds = progress.doubleValue
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            DispatchQueue.main.async {
                guard let self, self.pendingSeek == token else { return }
                self.pendingSeek = nil
                if finished { self.observedTime = seconds }
            }
        }
    }

    private func showSeekWait(_ waiting: Bool) {
        playButton.isHidden = waiting
        if waiting { seekSpinner.startAnimation(nil) }
        else { seekSpinner.stopAnimation(nil) }
    }

    private func followVideo(_ player: AVPlayer, to seconds: Double) {
        guard let item = player.currentItem, isActive else { return }
        if let videoScrub, !videoScrub.ending {
            videoScrub.move(to: seconds)
            return
        }
        // A second drag can start before the last exact position is ready.
        // Keep its target and playback intent, not a stale decoder time.
        // On a newly opened SMB movie, the first synchronous currentTime()
        // can stall the initial drag. The paused thumb already records it.
        let origin = videoScrub?.target ?? progress.trackingOrigin ?? seconds
        let rate = videoScrub?.resumeRate ?? (pendingSeek != nil ? 1 : player.rate)
        videoScrub?.invalidate()
        if pendingSeek != nil { item.cancelPendingSeeks() }
        pendingSeek = nil
        player.pause()
        func seek(_ tolerance: CMTime) -> VideoScrubber.Seek {
            { [weak self, weak player, weak item] time, done in
                guard let self, let player, let item, self.player === player,
                      player.currentItem === item else { done(false); return }
                self.seekCountForTesting += 1
                player.seek(to: time, toleranceBefore: tolerance, toleranceAfter: tolerance) { finished in
                    RunLoop.main.perform(inModes: [.common]) { done(finished) }
                }
            }
        }
        let scrub = VideoScrubber(origin: origin, rate: rate, network: session.volume == .network,
            availability: { [weak item] time in
                guard let item else { return .preparing }
                return VideoScrubber.availability(of: item, at: time)
            },
            seek: seek(.zero), previewSeek: previewTolerance.map(seek),
            interrupt: { [weak item] in item?.cancelPendingSeeks() })
        videoScrub = scrub
        scrub.onWait = { [weak self] in self?.showSeekWait($0) }
        scrub.onFinish = { [weak self, weak scrub, weak player, weak item] finished in
            guard let self, let scrub, self.videoScrub === scrub, let player, let item,
                  self.player === player, player.currentItem === item else { return }
            self.videoScrub = nil
            if finished { self.observedTime = scrub.target }
            let time = self.observedTime
            self.progress.doubleValue = time
            self.showElapsedTime(time)
            if self.isActive, scrub.resumeRate > 0, time < self.progress.maxValue {
                player.rate = scrub.resumeRate
            }
            self.updatePlaybackButton()
        }
        updatePlaybackButton()
        scrub.move(to: seconds)
    }

    private func showElapsedTime(_ seconds: Double) {
        let text = progress.isEnabled && seconds >= progress.maxValue
            ? totalTime.stringValue : VideoPosterInfo.durationText(of: seconds.rounded(.down))
        let value = text.isEmpty ? "0:00" : text
        guard elapsedTime.stringValue != value || seconds == 0 else { return }
        elapsedTime.stringValue = value
        progress.setAccessibilityValueDescription(elapsedTime.stringValue + " / " + totalTime.stringValue)
    }

    func setVideoMemoryPressure(_ level: MemoryPressureLevel) {
        videoMemoryPressure = level
        videoSource?.setMemoryPressure(level)
    }

    func preparePlaybackRetry() {
        retryOnReload = failedPlayback != nil && failedPlayback == session.current
    }

    @discardableResult
    func retryPlayback(afterRecoveryOf urls: Set<URL>? = nil) -> Bool {
        guard isActive, let failed = failedPlayback, failed == session.current,
              urls?.contains(failed.url) != false, let index = session.selection.first else { return false }
        videoItem = nil
        showMedia(item: failed, index: index)
        return true
    }

    /// 播放当前文件。仍在加载时可用已缓存的海报衔接打开动画。
    private func showMedia(item: MediaItem, index: Int) {
        canvas.isHidden = false
        guard videoItem != item || (retryOnReload && !session.isLoading && session.loadError == nil) else { return }
        pipeline.suspend(keepingVersionedFrames: true)
        teardownPlayer()
        failedPlayback = nil
        retryOnReload = false
        videoItem = item
        displayedURL = nil; displayedIndex = nil; displayedPhoto = nil
        videoPoster = item.isNativelyPlayableVideo ? backdrop(at: index, for: item) : nil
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
        // Do not construct an AVAsset for every movie passed during key repeat.
        // The file selection and its cached poster have already changed above.
        let deadline = DispatchWorkItem { [weak self] in
            guard let self, self.videoItem == item else { return }
            self.showPlaybackFailure(MediaLimits.Limit.timedOut.localizedDescription, for: item,
                                     error: MediaLimits.Limit.timedOut)
        }
        loadDeadline = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + (session.volume == .network ? 40 : 20), execute: deadline)
        videoTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 90_000_000)
                let source = try await Self.openSource(item)
                guard !Task.isCancelled, self?.isActive == true,
                      self?.videoItem == item, self?.session.current == item else { return }
                self?.videoSource = source
                source.setMemoryPressure(self?.videoMemoryPressure ?? .normal)
                source.onReadFailure { [weak self, weak source] error in
                    DispatchQueue.main.async {
                        guard let self, let source, self.videoSource === source, self.isActive else { return }
                        self.showPlaybackFailure(L("无法播放：") + error.localizedDescription, for: item, error: error)
                    }
                }
                let asset = source.asset
                let videoTracks = try await asset.loadTracks(withMediaType: .video)
                var videoTrack: AVAssetTrack?
                for track in videoTracks {
                    try Task.checkCancellation()
                    if try await track.load(.isPlayable) {
                        videoTrack = track
                        break
                    }
                }
                try Task.checkCancellation()
                // An audio track alone can make AVPlayer report ready and
                // accept seeks while the video layer never receives pixels.
                if item.isNativelyPlayableVideo, !videoTracks.isEmpty || item.url.isSSHLibrary, videoTrack == nil {
                    let message = item.url.isSSHLibrary ? L("系统无法播放") : L("无法解码，请用默认应用打开")
                    self?.showPlaybackFailure(source.readError?.localizedDescription ?? message, for: item, error: source.readError)
                    return
                }
                var size = CGSize.zero
                if let videoTrack {
                    size = try await MediaLimits.videoSize(videoTrack)
                } else if try await asset.loadTracks(withMediaType: .audio).isEmpty {
                    throw NSError(domain: "PhotoBrowser.Video", code: 1,
                        userInfo: [NSLocalizedDescriptionKey: L("此文件没有可播放的音视频轨道，请用默认应用打开")])
                }
                try Task.checkCancellation()
                let duration = try await asset.load(.duration).seconds
                try Task.checkCancellation()
                let player = try await Self.makePlayer(source: source, item: item)
                guard !Task.isCancelled, let self, self.isActive,
                      self.videoItem == item, self.session.current == item, self.videoAsset === asset else { return }
                self.previewTolerance = self.session.volume == .network
                    ? CMTime(seconds: 0.16, preferredTimescale: 600)
                    : (max(size.width, size.height) >= 3840 || duration >= 30
                       ? CMTime(seconds: 0.08, preferredTimescale: 600) : nil)
                // Silence the new player before attaching it to the canvas.
                // An explicit unmute belongs to this video only.
                let autoplay = item.isNativelyPlayableVideo && videoTrack != nil
                player.isMuted = autoplay
                player.actionAtItemEnd = .pause
                self.player = player
                self.playerStatus = player.currentItem?.observe(\.status, options: [.initial, .new]) { [weak self] observed, _ in
                    guard observed.status != .unknown else { return }
                    DispatchQueue.main.async {
                        guard let self, self.player?.currentItem === observed else { return }
                        self.loadDeadline?.cancel()
                        self.loadDeadline = nil
                        guard observed.status == .failed else { return }
                        let error = self.videoSource?.readError ?? observed.error
                        let fallback = item.url.isSSHLibrary ? L("系统无法播放") : L("无法解码，请用默认应用打开")
                        self.showPlaybackFailure(error?.localizedDescription ?? fallback, for: item, error: error)
                    }
                }
                if videoTrack != nil {
                    self.hasVideoTrack = true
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
                self.muteButton.isHidden = !autoplay
                self.muteButton.isEnabled = autoplay
                self.muteWidth.constant = autoplay ? 40 : 0
                if autoplay { self.updateMuteButton() }
                self.updatePlaybackWidth()
                self.controls.isHidden = false
                self.progress.isEnabled = VideoPosterInfo(duration: duration, pixelSize: size).hasDuration
                self.progress.maxValue = self.progress.isEnabled ? duration : 1
                self.progress.doubleValue = 0
                self.totalTime.stringValue = self.progress.isEnabled ? VideoPosterInfo.durationText(of: duration) : "–:––"
                self.showElapsedTime(0)
                if autoplay, self.view.window?.isMiniaturized != true { player.play() }
                self.updatePlaybackButton()
                self.displayedURL = item.url; self.displayedIndex = index
                self.timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self, weak player] time in
                    guard let self, let player, self.player === player else { return }
                    self.updatePlaybackButton()
                    guard time.seconds.isFinite, time.seconds >= 0 else { return }
                    self.observedTime = time.seconds
                    guard !self.progress.isScrubbing, self.videoScrub == nil, self.pendingSeek == nil else { return }
                    if self.progress.isEnabled { self.progress.doubleValue = time.seconds }
                    self.showElapsedTime(time.seconds)
                }
                self.endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
                    object: player.currentItem, queue: .main) { [weak self, weak player] _ in
                    guard let self, let player, self.player === player else { return }
                    self.updatePlaybackButton()
                    guard !self.progress.isScrubbing, self.videoScrub == nil,
                          self.pendingSeek == nil, self.progress.isEnabled else { return }
                    self.observedTime = self.progress.maxValue
                    self.progress.doubleValue = self.progress.maxValue
                    self.showElapsedTime(self.progress.maxValue)
                }
                self.reportStatus()
                // MOV identifiers are useful only for a video the user actually opened.
                if item.url.isFileURL, item.url.pathExtension.lowercased() == "mov", self.session.metadata(for: item)?.liveID == nil {
                    self.movieIdentifierTask = Task { [weak self] in
                        guard let id = try? await LivePhotoPair.movieIdentifier(asset), !Task.isCancelled,
                              let self, self.isActive, self.videoAsset === asset, self.session.current == item else { return }
                        self.session.mergeMetadata(PhotoMetadata(liveID: id), for: item)
                    }
                }
                // Audio inspection must not delay the first frame or change
                // the controls of a movie the user has since paged to.
                if autoplay, let audio = try? await asset.loadTracks(withMediaType: .audio),
                   audio.isEmpty, !Task.isCancelled, self.isActive, self.player === player {
                    player.isMuted = true
                    self.muteButton.isEnabled = false
                    self.updateMuteButton()
                }
            } catch {
                guard !Task.isCancelled, let self, self.videoItem == item else { return }
                let reason = self.videoSource?.readError ?? error
                self.showPlaybackFailure(L("无法播放：") + reason.localizedDescription, for: item, error: reason)
            }
        }
    }

    nonisolated private static func openSource(_ item: MediaItem) async throws -> VideoAssetSource {
        try Task.checkCancellation()
        if item.url.isFileURL {
            guard try await MediaFileWork.read({ _ in MediaEnumerator.isRegularFile(item.url) }) else {
                throw CocoaError(.fileReadUnknown)
            }
        }
        try Task.checkCancellation()
        return try VideoAssetSource(url: item.url, version: item.version, purpose: .playback)
    }

    nonisolated private static func makePlayer(source: VideoAssetSource, item: MediaItem) async throws -> AVPlayer {
        if item.url.isFileURL {
            guard try await MediaFileWork.read({ _ in item.version.matches(ThumbnailCache.stamp(of: item.url)) }) else {
                throw CocoaError(.fileReadUnknown)
            }
        }
        try Task.checkCancellation()
        return try source.makePlayer()
    }

    private func showPlaybackFailure(_ message: String, for item: MediaItem, error: Error? = nil) {
        guard videoItem == item, session.current == item else { return }
        teardownPlayer()
        // A status refresh alone must not retry an unsupported or corrupt file.
        videoItem = item
        failedPlayback = item
        if let error { session.networkReadFailed(item.url, error: error) }
        displayedURL = nil
        displayedIndex = nil
        canvas.display(nil, name: item.name)
        showMediaIcon(for: item)
        notice.stringValue = message
        notice.isHidden = false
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
        let playing = (videoScrub?.resumeRate ?? player?.rate ?? 0) > 0
        guard playing != playButtonShowsPause else { return }
        playButtonShowsPause = playing
        playButton.image = NSImage(systemSymbolName: playing ? "pause.fill" : "play.fill",
                                   accessibilityDescription: L("播放/暂停"))?
            .withSymbolConfiguration(.init(pointSize: 19, weight: .medium))
    }
    private func teardownPlayer() {
        guard videoItem != nil || player != nil || videoTask != nil else { return }
        loadDeadline?.cancel()
        loadDeadline = nil
        _ = progress.cancelTouch()
        videoScrub?.invalidate()
        videoScrub = nil
        hasVideoTrack = false
        muteButton.isHidden = true
        muteButton.isEnabled = false
        movieIdentifierTask?.cancel(); movieIdentifierTask = nil
        playerStatus = nil
        videoTask?.cancel(); videoTask = nil
        videoItem = nil; videoPoster = nil
        failedPlayback = nil; retryOnReload = false
        if let timeObserver { player?.removeTimeObserver(timeObserver) }; timeObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }; endObserver = nil
        player?.pause()
        canvas.detachVideo()
        // Only the view-layer attachment belongs to AppKit. Cancellation and
        // release of the retired player cannot delay the next selection.
        let old = player, source = videoSource
        player = nil
        videoSource = nil
        if old != nil || source != nil {
            Self.retiringPlayers.async {
                source?.cancelLoading()
                old?.currentItem?.cancelPendingSeeks()
                old?.replaceCurrentItem(with: nil)
            }
        }
        observedTime = 0
        previewTolerance = nil
        pendingSeek = nil
        controls.isHidden = true
    }

    func togglePlayback() -> Bool {
        guard let player else { return retryPlayback() }
        if let videoScrub {
            videoScrub.resumeRate = videoScrub.resumeRate > 0 ? 0 : 1
            updatePlaybackButton()
            return true
        }
        if player.rate > 0 { player.pause() }
        else if progress.isEnabled, observedTime >= progress.maxValue - 0.05 {
            let token = UUID()
            pendingSeek = token
            player.seek(to: .zero) { [weak self, weak player] finished in
                DispatchQueue.main.async {
                    guard let self, self.pendingSeek == token, self.player === player else { return }
                    self.pendingSeek = nil
                    if finished {
                        self.observedTime = 0
                        player?.play()
                    }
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
        guard !allowed else { updateDetail(); return }
        canvas.cancelScrolling()
        discardDetail()
        pageItem = nil
        pendingArrival = nil
        resizeWork?.cancel(); resizeWork = nil
        hoverHideWork?.cancel(); hoverHideWork = nil
        hoverLocationInCanvas = nil
        prevNavGlass.alphaValue = 0
        nextNavGlass.alphaValue = 0
        prevNavGlass.isHidden = true
        nextNavGlass.isHidden = true
        livePhoto.clear()
        teardownPlayer()
        loadedRevision = -1
        pipeline.reset(files: [])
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
        // A pause with fingers still down is not a new decode target.
        guard !canvas.isMagnifying, canvas.detailSource == nil,
              sampledTIFF == nil || sampledTIFF != session.current else { resizeWork = nil; return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isActive, !self.canvas.isMagnifying,
                  let kind = self.session.current?.kind, kind == .image || kind == .raw else { return }
            let size = self.previewPixelSize(zoom: self.canvas.zoom)
            guard size != self.pixels else { return }
            if self.canvas.zoom > 1 {
                guard size > self.pixels else { return }
                if let original = self.canvas.sourcePixelSize, let image = self.canvas.displayedImage {
                    let useful = min(PreviewDecoder.maximumEdge(for: original),
                                     Int(max(original.width, original.height)), size)
                    if max(image.width, image.height) >= useful - 1 { return }
                }
            }
            self.pixels = size
            self.showSelection()
        }
        resizeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func previewPixelSize(zoom: CGFloat) -> Int {
        let scale = view.window?.backingScaleFactor ?? 2
        let edge = max(canvas.bounds.width, canvas.bounds.height) * scale * zoom
        let cap = MediaLimits.previewSide(for: canvas.sourcePixelSize)
        return min(cap, max(512, Int(ceil(edge / 256)) * 256))
    }
}

/// Mouse tracking and horizontal touch input share the same continuous
/// action. The controller decides how to present video and audio.
private final class PlaybackSlider: NSSlider {
    private var mouseTracking = false
    private var mouseStart: Double?
    var discardingMouse: Bool { mouseTracking && mouseStart == nil }
    private struct Scrub {
        let start: Double
        let secondsPerPoint: Double
        var motion = SwipeMotion()
    }
    private var touch: Scrub?
    var trackingOrigin: Double? { mouseStart ?? touch?.start }
    var isScrubbing: Bool { trackingOrigin != nil }

    enum Update { case none, preview, release, cancel }

    func scrub(_ event: NSEvent) -> Update {
        guard !mouseTracking else { return .none }
        if event.phase.contains(.began) {
            touch = Scrub(start: doubleValue, secondsPerPoint: (maxValue - minValue) / max(1, bounds.width))
        }
        guard var drag = touch else { return .none }
        if event.phase.contains(.cancelled) { return .cancel }
        drag.motion.move(dx: event.scrollingDeltaX, dy: event.scrollingDeltaY, time: event.timestamp)
        touch = drag
        guard drag.motion.axis == .horizontal else {
            return drag.motion.axis == .vertical || event.phase.isTerminal ? .cancel : .none
        }
        doubleValue = min(maxValue, max(minValue, drag.start + drag.motion.distance * drag.secondsPerPoint))
        guard event.phase.contains(.ended) else { return .preview }
        guard abs(doubleValue - drag.start) > 1.0 / 600 else { return .cancel }
        touch = nil
        return .release
    }

    func cancelTouch() -> Bool {
        guard let start = trackingOrigin else { return false }
        doubleValue = start
        mouseStart = nil
        self.touch = nil
        return true
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        mouseTracking = true
        let original = doubleValue
        mouseStart = original
        super.mouseDown(with: event)
        mouseTracking = false
        guard mouseStart != nil else {
            // NSSlider may write the mouse-up value after Escape cancelled tracking.
            doubleValue = original
            return
        }
        mouseStart = nil
        sendAction(action, to: target)
    }
}

/// Only the visible chevrons have a wider single-click target. The underlying
/// canvas owns secondary clicks, pressure lookup and double-click sequences.
private final class NavigationHotspot: NSButton {
    var acceptsClick = false

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard acceptsClick, let event = NSApp.currentEvent,
              event.type == .leftMouseDown, event.clickCount == 1,
              !event.modifierFlags.contains(.control) else { return nil }
        return super.hitTest(point)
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
