import AppKit
import AVFoundation
import Photos
import PhotosUI
import PhotoBrowserCore

/// 只在已枚举的当前目录中找伴随视频。文件名仅用于缩小待核实的范围。
struct LivePhotoCatalog {
    enum Choice: Equatable {
        case none, check(MediaItem), play(MediaItem), choose
    }

    let movies: [MediaItem]
    private let byName: [String: [MediaItem]]

    init(_ items: [MediaItem]) {
        movies = items.filter { !$0.isDirectory && $0.kind == .video && $0.url.isFileURL && $0.url.pathExtension.lowercased() == "mov" }
        byName = Dictionary(grouping: movies, by: Self.stem)
    }

    private static func stem(_ item: MediaItem) -> String {
        (item.name as NSString).deletingPathExtension.lowercased()
    }

    static func supports(_ item: MediaItem) -> Bool {
        item.url.isFileURL && !item.isDirectory && item.kind == .image &&
            ["heic", "heif", "jpg", "jpeg"].contains(item.url.pathExtension.lowercased())
    }

    static func identifier(_ raw: String?) -> String? {
        guard let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        // 只对 UUID 归一化大小写，其他不透明标识必须逐字相同。
        return UUID(uuidString: text)?.uuidString ?? text
    }

    struct Candidates {
        var matching: [MediaItem] = []
        var unread: [MediaItem] = []
    }

    /// Names affect only the order in which to read identifiers. An unread
    /// movie is never proof of a unique match, even if the stem is identical.
    func firstChecks(for still: MediaItem, counts: PhotoCatalog.Counts, id: String,
                     metadata: (MediaItem) -> PhotoMetadata?) -> [MediaItem] {
        let named = (byName[Self.stem(still)] ?? []).filter {
            let info = metadata($0)
            return info?.inspected != true && Self.identifier(info?.liveID) == nil
        }
        if !named.isEmpty || counts.liveMovies[id] != nil { return Array(named.prefix(16)) }
        var result: [MediaItem] = []
        for movie in movies {
            let info = metadata(movie)
            if info?.inspected != true && Self.identifier(info?.liveID) == nil { result.append(movie) }
            if result.count == 16 { break }
        }
        return result
    }

    @concurrent func checks(for still: MediaItem, id: String, checkAll: Bool, counts: PhotoCatalog.Counts,
                            values: [URL: PhotoMetadata]) async -> [MediaItem] {
        if checkAll { return candidates(id: id) { values[$0.url] }.unread }
        return firstChecks(for: still, counts: counts, id: id) { values[$0.url] }
    }

    func candidates(id: String, metadata: (MediaItem) -> PhotoMetadata?) -> Candidates {
        var result = Candidates()
        for movie in movies {
            let info = metadata(movie)
            if let value = Self.identifier(info?.liveID) {
                if value == id { result.matching.append(movie) }
            } else if info?.inspected != true {
                result.unread.append(movie)
            }
        }
        return result
    }

    func choice(for still: MediaItem, counts: PhotoCatalog.Counts? = nil, metadata: (MediaItem) -> PhotoMetadata?) -> Choice {
        guard !movies.isEmpty, Self.supports(still) else { return .none }
        let info = metadata(still)
        let named = byName[Self.stem(still)] ?? []
        guard let id = Self.identifier(info?.liveID) else {
            guard info?.inspected != true, !named.isEmpty else { return .none }
            return named.count == 1 ? .check(named[0]) : .choose
        }
        // Browsing only needs cardinality and a possible unique match. Enumerate all
        // unread movies only on explicit verification, never on a thumbnail callback.
        let totals = counts ?? {
            var result = PhotoCatalog.Counts()
            for movie in movies {
                if let info = metadata(movie) { result.add(info, item: movie, by: 1) }
            }
            return result
        }()
        let matching = totals.liveMovies[id]
        let unread = movies.count - totals.inspectedMovies
        if unread > 0 {
            if matching == nil, unread == 1, let candidate = named.first(where: {
                let info = metadata($0)
                return info?.inspected != true && Self.identifier(info?.liveID) == nil
            }) { return .check(candidate) }
            return .choose
        }
        guard let matching else { return .none }
        if matching.count == 1, let movie = matching.values.first { return .play(movie) }
        return .choose
    }
}

struct LivePhotoPair {
    let still: MediaItem
    let movie: MediaItem
    let stillInfo: PhotoMetadata
    let movieID: String?
    let asset: AVURLAsset

    var matches: Bool {
        guard let identifier = LivePhotoCatalog.identifier(stillInfo.liveID) else { return false }
        return identifier == LivePhotoCatalog.identifier(movieID)
    }

    enum VerificationError: Error {
        case changedFile, missingPhoto, invalidSource
    }

    /// 只读 Apple 写入 MOV 的内容标识。轨道编号、相同文件名或相同拍摄时间都不能替代它。
    static func movieIdentifier(_ asset: AVURLAsset) async throws -> String? {
        let values = try await asset.loadMetadata(for: .quickTimeMetadata)
        let tags = AVMetadataItem.metadataItems(from: values, filteredByIdentifier: .quickTimeMetadataContentIdentifier)
        var ids = Set<String>()
        for tag in tags {
            try Task.checkCancellation()
            if let id = LivePhotoCatalog.identifier(try await tag.load(.stringValue)) { ids.insert(id) }
        }
        return ids.count == 1 ? ids.first : nil
    }

    static func unchanged(_ item: MediaItem) -> Bool {
        let stamp = ThumbnailCache.stamp(of: item.url)
        return item.version.matches(stamp)
    }

    @concurrent static func inspectStill(_ still: MediaItem) async throws -> PhotoMetadata {
        try await MediaFileWork.read(metadataRead: true) { cancelled in
            guard unchanged(still) else { throw VerificationError.changedFile }
            let readings = try PhotoMetadataInspector.read(items: [still], cancelled: cancelled)
            guard let info = readings.first(where: { $0.0 == still })?.1 else { throw VerificationError.missingPhoto }
            return info
        }
    }

    @concurrent static func inspectMovie(_ item: MediaItem) async throws -> PhotoMetadata {
        try Task.checkCancellation()
        guard try await MediaFileWork.read({ _ in unchanged(item) }) else { throw VerificationError.changedFile }
        let asset = AVURLAsset(url: item.url)
        let id = try await withTaskCancellationHandler {
            try await movieIdentifier(asset)
        } onCancel: { asset.cancelLoading() }
        try Task.checkCancellation()
        guard try await MediaFileWork.read({ _ in unchanged(item) }) else { throw VerificationError.changedFile }
        return PhotoMetadata(liveID: id, inspected: true)
    }

    /// 由一次显式点击触发。文件检查与缺失的照片标识读取都在后台执行。
    @concurrent static func verify(still: MediaItem, movie: MediaItem, known: PhotoMetadata?) async throws -> LivePhotoPair {
        guard LivePhotoCatalog.supports(still), !movie.isDirectory, movie.kind == .video,
              movie.url.pathExtension.lowercased() == "mov", still.url.isFileURL, movie.url.isFileURL,
              still.url.deletingLastPathComponent().browsingPath == movie.url.deletingLastPathComponent().browsingPath
        else { throw VerificationError.invalidSource }
        try Task.checkCancellation()
        guard try await MediaFileWork.read({ _ in unchanged(still) && unchanged(movie) }) else {
            throw VerificationError.changedFile
        }
        let info: PhotoMetadata
        if let known, LivePhotoCatalog.identifier(known.liveID) != nil {
            info = known
        } else {
            info = try await inspectStill(still)
        }
        try Task.checkCancellation()
        let asset = AVURLAsset(url: movie.url)
        let identifier: String? = try await withTaskCancellationHandler {
            guard let id = LivePhotoCatalog.identifier(info.liveID) else { return nil }
            let candidate = try await movieIdentifier(asset)
            if candidate == id {
                guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                    throw VerificationError.invalidSource
                }
                _ = try await MediaLimits.videoSize(track)
            }
            return candidate
        } onCancel: { asset.cancelLoading() }
        try Task.checkCancellation()
        guard try await MediaFileWork.read({ _ in unchanged(still) && unchanged(movie) }) else {
            throw VerificationError.changedFile
        }
        return LivePhotoPair(still: still, movie: movie, stillInfo: info, movieID: identifier, asset: asset)
    }

    @concurrent func canPlayMovie() async throws -> Bool {
        guard matches, try await asset.load(.isPlayable),
              try await !asset.loadTracks(withMediaType: .video).isEmpty else { return false }
        try Task.checkCancellation()
        return try await MediaFileWork.read { _ in Self.unchanged(still) && Self.unchanged(movie) }
    }
}

/// 让原有画布继续接收缩放、右键和拖出照片。播放只叠加显示，不改写选区或文件列表。
private final class LivePhotoSurface: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@MainActor
final class LivePhotoPlayback: NSObject, PHLivePhotoViewDelegate {
    private let session: BrowserSession
    private weak var canvas: ImageCanvas?
    private let surface = LivePhotoSurface()
    private let badge = controlMaterial()
    private let button = NSButton()
    private var catalog = LivePhotoCatalog([])
    private var revision = -1
    private var still: MediaItem?
    private(set) var choice: LivePhotoCatalog.Choice = .none
    private var activeMovie: MediaItem?
    private var chosenByUser = false
    private var activity: UUID?
    private var task: Task<Void, Never>?
    private var candidateMenu: NSMenu?
    private var continueFor: MediaItem?
    private var request: PHLivePhotoRequestID?
    private var native: PHLivePhotoView?
    private var player: AVPlayer?
    private var status: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var failureObserver: NSObjectProtocol?
    private var messageReset: DispatchWorkItem?
    private var deadline: DispatchWorkItem?
    var isBusy: Bool { activity != nil }
    var hasPlaybackSurface: Bool { native != nil || player != nil }

    deinit {
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }
    }

    init(session: BrowserSession) {
        self.session = session
        super.init()
    }

    func install(in parent: NSView, above canvas: ImageCanvas) {
        self.canvas = canvas
        surface.translatesAutoresizingMaskIntoConstraints = false
        surface.isHidden = true
        parent.addSubview(surface, positioned: .above, relativeTo: canvas)
        button.isBordered = false
        button.imagePosition = .imageLeading
        button.font = .systemFont(ofSize: 12.5, weight: .medium)
        button.target = self
        button.action = #selector(toggle)
        button.translatesAutoresizingMaskIntoConstraints = false
        let box = NSView()
        box.addSubview(button)
        badge.cornerRadius = 16
        badge.enableInteractionFeedback()
        badge.contentView = box
        badge.translatesAutoresizingMaskIntoConstraints = false
        badge.isHidden = true
        parent.addSubview(badge)
        NSLayoutConstraint.activate([
            surface.topAnchor.constraint(equalTo: canvas.topAnchor),
            surface.bottomAnchor.constraint(equalTo: canvas.bottomAnchor),
            surface.leadingAnchor.constraint(equalTo: canvas.leadingAnchor),
            surface.trailingAnchor.constraint(equalTo: canvas.trailingAnchor),
            badge.topAnchor.constraint(equalTo: canvas.topAnchor, constant: 12),
            badge.trailingAnchor.constraint(equalTo: canvas.trailingAnchor, constant: -16),
            box.heightAnchor.constraint(equalToConstant: 32),
            button.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12),
            button.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -12),
            button.centerYAnchor.constraint(equalTo: box.centerYAnchor)
        ])
    }

    func clear() {
        update(nil)
        revision = -1
        catalog = LivePhotoCatalog([])
    }

    func update(_ item: MediaItem?) {
        if item != still {
            continueFor = nil
            stop()
            still = item
        }
        guard let item, LivePhotoCatalog.supports(item) else {
            choice = .none
            badge.isHidden = true
            return
        }
        if revision != session.catalogRevision {
            continueFor = nil
            if isBusy { stop() }
            revision = session.catalogRevision
            catalog = session.photoCatalog.liveCatalog
        }
        choice = catalog.choice(for: item, counts: session.photoCatalog.counts, metadata: session.metadata(for:))
        if activeMovie != nil, !chosenByUser, choice == .choose {
            fail(L("有多个候选视频"))
            return
        }
        if !isBusy && messageReset == nil { showChoice() }
    }

    private func showChoice() {
        switch choice {
        case .none: badge.isHidden = true
        case .play: label(L("播放实况"))
        case .check, .choose:
            guard let still else { return }
            let id = LivePhotoCatalog.identifier(session.metadata(for: still)?.liveID)
            let unread = catalog.movies.count - (id == nil ? 0 : session.photoCatalog.counts.inspectedMovies)
            if unread > 0 {
                let action = continueFor == still ? L("继续检查实况（%@）", String(unread)) :
                    (unread > 1 ? L("检查实况（%@）", String(unread)) : L("检查实况"))
                label(action,
                      hint: L("核对当前文件夹中尚未识别的 %@ 个 MOV，可取消", String(unread)))
            } else {
                label(L("选择实况视频…"))
            }
        }
    }

    private func label(_ title: String, symbol: String = "livephoto", hint: String? = nil) {
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        button.title = " " + title
        button.toolTip = hint ?? title
        button.setAccessibilityLabel(title)
        badge.isHidden = false
    }

    @objc func toggle() {
        guard !isBusy else { stop(); return }
        guard let still, let canvas, canvas.displayedURL == still.url, canvas.zoom == 1,
              session.current == still else { return }
        canvas.window?.makeFirstResponder(canvas)
        guard choice != .none else { return }
        messageReset?.cancel()
        messageReset = nil
        switch choice {
        case .none: return
        case .play(let movie):
            begin(still, movie: movie, explicit: false)
        case .check, .choose:
            resolveCandidates(for: still, checkAll: continueFor == still)
        }
    }

    /// 只有用户点了检查，才核对尚无标识的 MOV。只读当前目录，后续照片共享已核对的结果。
    private func setDeadline(_ token: UUID) {
        deadline?.cancel()
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.isCurrent(token) else { return }
            self.fail(L("实况加载超时"))
        }
        deadline = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: timeout)
    }

    private func resolveCandidates(for still: MediaItem, checkAll: Bool) {
        let token = UUID()
        activity = token
        setDeadline(token)
        activeMovie = nil
        label(L("取消检查"), symbol: "xmark")
        task = Task { [weak self] in
            guard let self else { return }
            var info = self.session.metadata(for: still)
            if info?.liveID == nil {
                do {
                    let read = try await LivePhotoPair.inspectStill(still)
                    guard self.isCurrent(token) else { return }
                    self.session.mergeMetadata(read, for: still)
                    info = read
                } catch {
                    if self.isCurrent(token) { self.fail(L("无法读取实况")) }
                    return
                }
            }
            guard let id = LivePhotoCatalog.identifier(info?.liveID) else {
                self.fail(L("未匹配到实况"))
                return
            }
            let pending = await self.catalog.checks(for: still, id: id, checkAll: checkAll,
                                                     counts: self.session.photoCatalog.counts,
                                                     values: self.session.photoCatalog.filterValues)
            var failed = 0
            for (offset, movie) in pending.enumerated() {
                guard self.isCurrent(token), !Task.isCancelled else { return }
                self.setDeadline(token)
                if pending.count > 1 {
                    self.label(L("检查 %@/%@", String(offset + 1), String(pending.count)), symbol: "xmark", hint: L("取消检查"))
                }
                // 暂时不可访问的 MOV 仍属未核对，不能由此断言某个可读文件是唯一匹配。
                guard let result = try? await LivePhotoPair.inspectMovie(movie), self.isCurrent(token) else {
                    failed += 1
                    continue
                }
                self.session.mergeMetadata(result, for: movie)
                if !checkAll && LivePhotoCatalog.identifier(result.liveID) == id { break }
            }
            guard self.isCurrent(token), !Task.isCancelled else { return }
            self.deadline?.cancel()
            self.deadline = nil
            let counts = self.session.photoCatalog.counts
            let matches = counts.liveMovies[id].map { Array($0.values) } ?? []
            let unread = max(0, self.catalog.movies.count - counts.inspectedMovies)
            let remaining = checkAll ? 0 : max(0, unread - failed)
            self.update(still)
            guard self.isCurrent(token) else { return }
            if matches.isEmpty && remaining > 0 {
                self.continueFor = still
                self.stop()
            } else if matches.isEmpty {
                self.fail(unread == 0 ? L("未匹配到实况") : L("视频未能读取"))
            } else if matches.count == 1 && unread == 0 {
                self.begin(still, movie: matches[0], explicit: false)
            } else {
                self.choose(matches, remaining: remaining, failed: failed, for: still, token: token)
            }
        }
    }

    private func choose(_ candidates: [MediaItem], remaining: Int, failed: Int, for still: MediaItem, token: UUID) {
        let menu = NSMenu(title: L("选择实况视频"))
        menu.autoenablesItems = false
        menu.addItem(.sectionHeader(title: L("选择实况视频")))
        for movie in candidates.sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) {
            let stamp = movie.version
            let duration: Double
            if let info = VideoPosterStore.shared.cachedInfo(for: movie.url, stamp: stamp), info.hasDuration {
                duration = info.duration
            } else {
                duration = 0
            }
            guard isCurrent(token) else { return }
            let entry = menu.addItem(withTitle: movie.name, action: #selector(selectCandidate(_:)), keyEquivalent: "")
            let length = VideoPosterInfo.durationText(of: duration)
            let size = ByteCountFormatter.string(fromByteCount: movie.size, countStyle: .file)
            entry.subtitle = length.isEmpty ? size : "\(length) · \(size)"
            entry.target = self
            entry.representedObject = movie
        }
        if remaining > 0 {
            menu.addItem(.separator())
            let more = menu.addItem(withTitle: L("继续检查实况（%@）", String(remaining)),
                                    action: #selector(continueChecking), keyEquivalent: "")
            more.target = self
        }
        if failed > 0 {
            menu.addItem(.sectionHeader(title: L("%@ 个视频未能读取", String(failed))))
        }
        guard isCurrent(token), self.still == still else { return }
        label(L("选择实况视频…"))
        candidateMenu = menu
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: badge)
        candidateMenu = nil
        if isCurrent(token) { stop() }
    }

    @objc private func continueChecking() {
        guard let still, let token = activity, isCurrent(token) else { return }
        resolveCandidates(for: still, checkAll: true)
    }

    @objc private func selectCandidate(_ sender: NSMenuItem) {
        guard let movie = sender.representedObject as? MediaItem, let still,
              let token = activity, isCurrent(token), catalog.movies.contains(movie) else { return }
        // 只对本次播放生效。下一张照片即使同 ID，也不继承选择。
        begin(still, movie: movie, explicit: true)
    }

    private func begin(_ still: MediaItem, movie: MediaItem, explicit: Bool) {
        let token = UUID()
        activity = token
        continueFor = nil
        setDeadline(token)
        activeMovie = movie
        chosenByUser = explicit
        label(L("取消检查"), symbol: "xmark")
        let known = session.metadata(for: still)
        task = Task { [weak self] in
            do {
                let pair = try await LivePhotoPair.verify(still: still, movie: movie, known: known)
                guard let self, self.isCurrent(token) else { return }
                self.session.mergeMetadata(pair.stillInfo, for: still)
                if let id = pair.movieID { self.session.mergeMetadata(PhotoMetadata(liveID: id), for: movie) }
                guard self.isCurrent(token) else { return }
                self.update(still)
                guard self.isCurrent(token) else { return }
                guard pair.matches else {
                    self.fail(L("未匹配到实况"))
                    return
                }
                guard LivePhotoCatalog.identifier(self.session.metadata(for: still)?.liveID) == pair.movieID,
                      LivePhotoCatalog.identifier(self.session.metadata(for: movie)?.liveID) == pair.movieID else {
                    self.fail(L("实况标识已更改"))
                    return
                }
                self.requestPlayback(pair, token: token)
            } catch {
                guard let self, self.isCurrent(token) else { return }
                self.fail(error is LivePhotoPair.VerificationError ? L("请重新读取文件夹") : L("无法读取实况"))
            }
        }
    }

    private func isCurrent(_ token: UUID) -> Bool {
        token == activity && session.current == still && canvas?.displayedURL == still?.url && canvas?.zoom == 1
    }

    private func requestPlayback(_ pair: LivePhotoPair, token: UUID) {
        label(L("取消加载"), symbol: "xmark")
        let scale = surface.window?.backingScaleFactor ?? 2
        let size = CGSize(width: surface.bounds.width * scale, height: surface.bounds.height * scale)
        setDeadline(token)
        request = PHLivePhoto.request(withResourceFileURLs: [pair.still.url, pair.movie.url],
                                      placeholderImage: nil, targetSize: size, contentMode: .aspectFit) { [weak self] photo, info in
            guard let self, self.isCurrent(token) else { return }
            if info[PHLivePhotoInfoCancelledKey] as? Bool == true { self.stop(); return }
            guard info[PHLivePhotoInfoIsDegradedKey] as? Bool != true || info[PHLivePhotoInfoErrorKey] != nil else { return }
            self.request = nil
            if let photo {
                self.showNative(photo)
            } else {
                self.playVerifiedMovie(pair, token: token)
            }
        }
    }

    private func showNative(_ photo: PHLivePhoto) {
        let view = PHLivePhotoView(frame: surface.bounds)
        view.autoresizingMask = [.width, .height]
        view.delegate = self
        view.contentMode = .aspectFit
        view.livePhoto = photo
        view.livePhotoBadgeView?.isHidden = true
        surface.addSubview(view)
        surface.isHidden = false
        native = view
        label(L("停止实况"), symbol: "stop.fill")
        view.startPlayback(with: .full)
    }

    func livePhotoView(_ livePhotoView: PHLivePhotoView, didEndPlaybackWith playbackStyle: PHLivePhotoViewPlaybackStyle) {
        guard livePhotoView === native else { return }
        stop()
    }

    /// 系统无法合成实况时，仅对刚核实相同内容标识且版本未变的可播放 MOV 使用 AVPlayer。
    private func playVerifiedMovie(_ pair: LivePhotoPair, token: UUID) {
        task = Task { [weak self] in
            do {
                guard try await pair.canPlayMovie() else {
                    throw LivePhotoPair.VerificationError.invalidSource
                }
                guard let self, self.isCurrent(token) else { return }
                let item = AVPlayerItem(asset: pair.asset)
                let player = AVPlayer(playerItem: item)
                self.player = player
                let layer = AVPlayerLayer(player: player)
                layer.videoGravity = .resizeAspect
                self.surface.layer = layer
                self.surface.wantsLayer = true
                self.surface.isHidden = false
                self.label(L("停止实况"), symbol: "stop.fill")
                self.status = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                    guard item.status == .failed else { return }
                    DispatchQueue.main.async {
                        guard let self, self.isCurrent(token) else { return }
                        self.fail(L("无法播放实况"))
                    }
                }
                self.endObserver = NotificationCenter.default.addObserver(
                    forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { if self?.activity == token { self?.stop() } }
                }
                self.failureObserver = NotificationCenter.default.addObserver(
                    forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { if self?.activity == token { self?.fail(L("无法播放实况")) } }
                }
                player.play()
            } catch {
                guard let self, self.isCurrent(token) else { return }
                self.fail(L("无法播放实况"))
            }
        }
    }

    func stop() {
        activity = nil
        activeMovie = nil
        task?.cancel(); task = nil
        deadline?.cancel(); deadline = nil
        messageReset?.cancel(); messageReset = nil
        candidateMenu?.cancelTracking()
        candidateMenu = nil
        if let request { PHLivePhoto.cancelRequest(withRequestID: request) }
        request = nil
        native?.delegate = nil
        native?.stopPlayback()
        native?.livePhoto = nil
        native?.removeFromSuperview()
        native = nil
        status = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }
        endObserver = nil
        failureObserver = nil
        player?.pause()
        if player != nil {
            (surface.layer as? AVPlayerLayer)?.player = nil
            surface.layer = nil
            surface.wantsLayer = false
        }
        player = nil
        surface.isHidden = true
        showChoice()
    }

    private func fail(_ message: String) {
        stop()
        label(message, symbol: "exclamationmark.circle")
        let reset = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.messageReset = nil
            self.update(self.still)
        }
        messageReset = reset
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: reset)
    }
}
