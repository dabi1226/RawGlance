import AVFoundation
import CoreGraphics
import Foundation

extension MediaLimits {
    /// Check encoded sizes as well as the display transform before handing the
    /// track to a decoder. A small clean aperture can hide a much larger frame.
    public static func videoSize(_ track: AVAssetTrack) async throws -> CGSize {
        let natural = try await track.load(.naturalSize)
        guard acceptsVideo(natural) else { throw Limit.video }
        try Task.checkCancellation()
        for format in try await track.load(.formatDescriptions) {
            let raster = CMVideoFormatDescriptionGetDimensions(format)
            guard acceptsVideo(CGSize(width: Int(raster.width), height: Int(raster.height))) else { throw Limit.video }
        }
        let transform = try await track.load(.preferredTransform)
        guard [transform.a, transform.b, transform.c, transform.d, transform.tx, transform.ty].allSatisfy(\.isFinite)
        else { throw Limit.video }
        let rect = CGRect(origin: .zero, size: natural).applying(transform)
        let size = CGSize(width: abs(rect.width), height: abs(rect.height))
        guard acceptsVideo(size) else { throw Limit.video }
        return size
    }
}

/// What AVFoundation can say about a video file before anyone decodes a frame of it.
public struct VideoPosterInfo: Equatable, Sendable {
    /// Length in seconds; `0` when the container does not declare one.
    public let duration: Double
    /// The picture's size, already turned by the track's preferred transform.
    public let pixelSize: CGSize

    public init(duration: Double, pixelSize: CGSize) {
        self.duration = duration
        self.pixelSize = pixelSize
    }

    public var hasDuration: Bool { Self.canDisplay(duration) }

    private static func canDisplay(_ seconds: Double) -> Bool {
        seconds.isFinite && seconds > 0 && seconds.rounded() < Double(Int.max)
    }

    /// `8:42`, or `1:02:03` past the hour. Empty when the length is unknown.
    public var durationText: String { VideoPosterInfo.durationText(of: duration) }

    public static func durationText(of seconds: Double) -> String {
        guard canDisplay(seconds) else { return "" }
        let total = Int(seconds.rounded())
        let hours = total / 3600
        let minutes = (total / 60) % 60
        let remainder = total % 60
        return hours > 0
            ? String(format: "%lld:%02d:%02d", Int64(hours), minutes, remainder)
            : String(format: "%d:%02d", minutes, remainder)
    }
}

/// Still frames and lengths for video files.
///
/// The wall and list both draw a real frame for a video instead of a generic
/// film icon, and they need the length even when the frame has not been decoded yet (the tile
/// shows the duration before the picture arrives). Both answers come from the same AVFoundation
/// read, so they are kept together and cached per file version:
///
/// * `poster(for:maxPixelSize:)` is the synchronous path the thumbnail pipelines use; it runs on
///   their worker queue, never on the main thread.
/// * `info(for:completion:)` is the asynchronous path a cell uses for the duration badge; asks for
///   the same file share one read.
public final class VideoPosterStore {
    public static let shared = VideoPosterStore()

    public struct Poster {
        public let image: CGImage
        public let info: VideoPosterInfo
        public let edge: Int
    }

    /// A video the system cannot open has no poster; this says why instead of failing silently.
    public struct UnsupportedContainer: LocalizedError {
        public let fileExtension: String
        public var errorDescription: String? {
            fileExtension.isEmpty
                ? L("这个视频容器系统无法解码，请用默认应用打开")
                : L("系统无法解码 .%@ 视频，请用默认应用打开", fileExtension)
        }
    }

    private final class Entry {
        let info: VideoPosterInfo
        let image: CGImage?
        let edge: Int
        init(info: VideoPosterInfo, image: CGImage?, edge: Int) {
            self.info = info; self.image = image; self.edge = edge
        }
        var cost: Int { image.map { $0.bytesPerRow * $0.height } ?? 0 }
    }

    private let cache = NSCache<NSString, Entry>()
    private let queue = DispatchQueue(label: "PhotoBrowser.videoPoster", qos: .userInitiated)
    private let lock = NSLock()
    private var latestKeyByPath: [String: String] = [:]
    /// A cell keeps this token only while it still displays that version of the file.
    /// Independent subscribers share a read without extending each other's lifetimes.
    public final class InfoToken: Sendable {
        public init() {}
    }

    private struct Subscriber {
        weak var token: InfoToken?
        let scoped: Bool
        let callback: (VideoPosterInfo?) -> Void

        var active: Bool { !scoped || token != nil }

        func deliver(_ value: VideoPosterInfo?) {
            if Thread.isMainThread {
                if active { callback(value) }
            } else {
                DispatchQueue.main.async { if active { callback(value) } }
            }
        }
    }

    private var waiting: [String: [Subscriber]] = [:]
    private let loadInfo: (URL, () -> Bool) throws -> VideoPosterInfo
    /// Files whose header could not be read at all, so a folder of broken videos does not retry
    /// every time a cell is reused.
    private var unreadable = Set<String>()

    /// Tests and the settings page replace the shared store; the default keeps a poster-sized
    /// window of decoded frames in memory, since the disk cache holds the tiles anyway.
    public convenience init(memoryBudget: Int = 128 * 1024 * 1024) {
        self.init(memoryBudget: memoryBudget, loadInfo: Self.readInfo)
    }

    init(memoryBudget: Int, loadInfo: @escaping (URL, () -> Bool) throws -> VideoPosterInfo) {
        self.loadInfo = loadInfo
        cache.totalCostLimit = memoryBudget
        cache.countLimit = 4096 // Entries with just a duration have no bitmap cost.
    }

    public func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        latestKeyByPath.removeAll()
        unreadable.removeAll()
        cache.removeAllObjects()
    }

    // MARK: - Info

    /// The length already known for this file, or `nil`. Pure memory lookup; never touches disk/SMB.
    public func cachedInfo(for url: URL, stamp: MediaVersion? = nil) -> VideoPosterInfo? {
        let path = url.browsingPath
        let key: String?
        if let stamp {
            key = Self.makeKey(path: path, stamp: stamp)
        } else {
            lock.lock()
            key = latestKeyByPath[path]
            lock.unlock()
        }
        guard let key else { return nil }
        return cache.object(forKey: key as NSString)?.info
    }

    /// Length and picture size, answered on the main queue. Concurrent asks for one file share a
    /// single read; never stats the file on the caller's thread when `stamp` is omitted.
    public func info(for url: URL, stamp: MediaVersion? = nil,
                     token: InfoToken? = nil, completion: @escaping (VideoPosterInfo?) -> Void) {
        let subscriber = Subscriber(token: token, scoped: token != nil, callback: completion)
        guard MediaKind.isNativelyPlayable(videoExtension: url.pathExtension) else {
            subscriber.deliver(nil)
            return
        }
        let path = url.browsingPath
        if let stamp {
            enqueueInfo(url: url, path: path, key: Self.makeKey(path: path, stamp: stamp), subscriber: subscriber)
        } else if let info = cachedInfo(for: url) {
            subscriber.deliver(info)
        } else {
            queue.async { [weak self] in
                guard let self, subscriber.active else { return }
                let key = Self.makeKey(path: path, stamp: ThumbnailCache.stamp(of: url))
                self.enqueueInfo(url: url, path: path, key: key, subscriber: subscriber)
            }
        }
    }

    private func enqueueInfo(url: URL, path: String, key: String, subscriber: Subscriber) {
        if let hit = cache.object(forKey: key as NSString) { subscriber.deliver(hit.info); return }
        lock.lock()
        if unreadable.contains(key) { lock.unlock(); subscriber.deliver(nil); return }
        let start = waiting[key] == nil
        waiting[key, default: []].append(subscriber)
        lock.unlock()
        if start { startInfo(url: url, path: path, key: key) }
    }

    private func startInfo(url: URL, path: String, key: String) {
        queue.async { [weak self] in
            guard let self else { return }
            var interrupted = false
            func needed() -> Bool {
                if !self.lock.withLock({ self.waiting[key]?.contains(where: \.active) == true }) {
                    interrupted = true
                }
                return !interrupted
            }
            let info: VideoPosterInfo?
            do {
                guard needed() else { throw CancellationError() }
                // A poster job may already have fetched the duration while this
                // request was waiting behind a different movie.
                info = try self.cache.object(forKey: key as NSString)?.info ?? self.loadInfo(url, needed)
            } catch is CancellationError where interrupted {
                // A cell may have returned while AVFoundation was cancelling.
                let retry = self.lock.withLock {
                    if self.waiting[key]?.contains(where: \.active) == true { return true }
                    self.waiting[key] = nil
                    return false
                }
                if retry { self.startInfo(url: url, path: path, key: key) }
                return
            } catch { info = nil }
            self.publish(info, for: key, path: path)
        }
    }

    private func publish(_ info: VideoPosterInfo?, for key: String, path: String) {
        DispatchQueue.main.async {
            let subscribers = self.lock.withLock { self.waiting.removeValue(forKey: key) ?? [] }
            guard subscribers.contains(where: \.active) else { return }
            if let info {
                self.store(info: info, image: nil, edge: 0, for: key, path: path)
            } else {
                self.lock.withLock {
                    if self.unreadable.count >= 1024 { self.unreadable.removeAll(keepingCapacity: true) }
                    self.unreadable.insert(key)
                }
            }
            for subscriber in subscribers { subscriber.deliver(info) }
        }
    }

    // MARK: - Poster frames

    /// A still frame from near the start of the video. Blocking: the thumbnail pipelines call it
    /// from their worker queue, and the answer is cached by file version and requested edge.
    public func poster(for url: URL, maxPixelSize: Int,
                       stamp: MediaVersion? = nil,
                       shouldContinue: () -> Bool = { true }) throws -> Poster {
        guard shouldContinue() else { throw CancellationError() }
        let edge = min(MediaLimits.previewSide, max(1, maxPixelSize))
        let path = url.browsingPath
        let expected = stamp ?? ThumbnailCache.stamp(of: url)
        let key = Self.makeKey(path: path, stamp: expected)
        if let hit = cache.object(forKey: key as NSString), let image = hit.image, hit.edge >= edge {
            return Poster(image: image, info: hit.info, edge: hit.edge)
        }
        return try decode(url: url, path: path, edge: edge, key: key, expected: expected, shouldContinue: shouldContinue)
    }

    private func decode(url: URL, path: String, edge: Int, key: String, expected: MediaVersion,
                        shouldContinue: () -> Bool) throws -> Poster {
        let fileExtension = url.pathExtension.lowercased()
        guard MediaKind.isNativelyPlayable(videoExtension: fileExtension) else {
            throw UnsupportedContainer(fileExtension: fileExtension)
        }
        guard MediaEnumerator.isRegularFile(url) else { throw CocoaError(.fileReadUnknown) }
        let asset = AVURLAsset(url: url)
        defer { asset.cancelLoading() }
        let (_, size) = try Self.loadFirstVideoTrack(asset, shouldContinue: shouldContinue)
        let duration = try VideoPosterStore.loadDuration(asset, shouldContinue: shouldContinue)
        guard shouldContinue() else { throw CancellationError() }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: edge, height: edge)
        // Tolerances of infinity let AVFoundation answer with the nearest key frame instead of
        // decoding up to the exact instant, which is the difference between a poster in
        // milliseconds and a seek through a multi-gigabyte file.
        generator.requestedTimeToleranceBefore = .positiveInfinity
        generator.requestedTimeToleranceAfter = .positiveInfinity
        // A frame at zero is very often black; ten percent in, capped at five seconds, lands on
        // real content for anything longer than a blink.
        let seconds = duration.isFinite && duration > 0 ? min(max(duration * 0.1, 0), 5) : 1
        guard let image = try VideoPosterStore.stillImage(generator, at: CMTime(seconds: seconds, preferredTimescale: 600),
                                                          shouldContinue: shouldContinue) else {
            throw NSError(domain: "PhotoBrowser.VideoPoster", code: 1, userInfo: [
                NSLocalizedDescriptionKey: L("无法读取视频画面")
            ])
        }
        guard shouldContinue() else { throw CancellationError() }
        guard expected.matches(ThumbnailCache.stamp(of: url)) else { throw CocoaError(.fileReadUnknown) }
        let poster = Poster(image: image, info: VideoPosterInfo(duration: duration, pixelSize: size), edge: edge)
        store(info: poster.info, image: image, edge: edge, for: key, path: path)
        return poster
    }

    private static func makeKey(path: String, stamp: MediaVersion) -> String {
        "\(path)|\(stamp.cacheKey)"
    }

    private func store(info: VideoPosterInfo, image: CGImage?, edge: Int, for key: String, path: String) {
        lock.lock(); defer { lock.unlock() }
        if latestKeyByPath.count >= 4096 { latestKeyByPath.removeAll(keepingCapacity: true) }
        latestKeyByPath[path] = key
        unreadable.remove(key)
        guard let existing = cache.object(forKey: key as NSString) else {
            cache.setObject(Entry(info: info, image: image, edge: edge), forKey: key as NSString,
                            cost: image.map { $0.bytesPerRow * $0.height } ?? 0)
            return
        }
        // Keep whichever entry carries the better picture; the information is the same file's.
        let keepsImage = existing.image != nil && existing.edge >= edge
        let merged = keepsImage ? existing : Entry(info: info, image: image ?? existing.image,
                                                   edge: image != nil ? edge : existing.edge)
        cache.setObject(merged, forKey: key as NSString, cost: merged.cost)
    }

    // MARK: - AVFoundation, bridged to the blocking callers

    /// The pipelines decode on plain dispatch queues, so the async AVFoundation APIs are awaited
    /// behind a semaphore. Never call this from the main thread.
    /// 文件已滚出需求范围时释放解码槽位。按原超时封顶，避免长视频占住整个缩略图管线。
    private static func wait(_ signal: DispatchSemaphore, seconds: Int, shouldContinue: () -> Bool) throws -> Bool {
        let deadline = DispatchTime.now() + .seconds(seconds)
        while shouldContinue() {
            if signal.wait(timeout: min(deadline, .now() + .milliseconds(20))) == .success { return true }
            if DispatchTime.now() >= deadline { return false }
        }
        throw CancellationError()
    }

    private static func loadDuration(_ asset: AVURLAsset, shouldContinue: () -> Bool = { true }) throws -> Double {
        guard shouldContinue() else { throw CancellationError() }
        var seconds = 0.0
        let semaphore = DispatchSemaphore(value: 0)
        let task = Task {
            seconds = (try? await asset.load(.duration).seconds) ?? 0
            semaphore.signal()
        }
        defer { task.cancel() }
        return try wait(semaphore, seconds: 15, shouldContinue: shouldContinue) ? seconds : 0
    }

    private static func stillImage(_ generator: AVAssetImageGenerator, at time: CMTime,
                                   shouldContinue: () -> Bool) throws -> CGImage? {
        guard shouldContinue() else { throw CancellationError() }
        var image: CGImage?
        let semaphore = DispatchSemaphore(value: 0)
        let task = Task {
            image = try? await generator.image(at: time).image
            semaphore.signal()
        }
        defer {
            task.cancel()
            generator.cancelAllCGImageGeneration()
        }
        return try wait(semaphore, seconds: 30, shouldContinue: shouldContinue) ? image : nil
    }

    /// Used by the asynchronous path, which has no frame to decode.
    private static func readInfo(url: URL, shouldContinue: () -> Bool) throws -> VideoPosterInfo {
        guard shouldContinue() else { throw CancellationError() }
        guard MediaEnumerator.isRegularFile(url) else { throw CocoaError(.fileReadUnknown) }
        let asset = AVURLAsset(url: url)
        defer { asset.cancelLoading() }
        let duration = try VideoPosterStore.loadDuration(asset, shouldContinue: shouldContinue)
        guard shouldContinue() else { throw CancellationError() }
        let track = try? VideoPosterStore.loadFirstVideoTrack(asset, shouldContinue: shouldContinue)
        guard shouldContinue() else { throw CancellationError() }
        let size = track.map { $0.1 } ?? .zero
        guard duration > 0 || size.width > 0 else {
            throw NSError(domain: "PhotoBrowser.VideoPoster", code: 2, userInfo: [
                NSLocalizedDescriptionKey: L("无法读取视频信息")
            ])
        }
        return VideoPosterInfo(duration: duration, pixelSize: size)
    }

    /// Natural size with the track's preferred transform applied, so a portrait clip is not
    /// reported as landscape.
    private static func loadFirstVideoTrack(_ asset: AVURLAsset, shouldContinue: () -> Bool) throws -> (AVAssetTrack, CGSize) {
        var result: (AVAssetTrack, CGSize)?
        var thrown: Error?
        let semaphore = DispatchSemaphore(value: 0)
        let task = Task {
            do {
                if let track = try await asset.loadTracks(withMediaType: .video).first {
                    result = (track, try await MediaLimits.videoSize(track))
                }
            } catch {
                thrown = error
            }
            semaphore.signal()
        }
        defer { task.cancel() }
        guard try wait(semaphore, seconds: 15, shouldContinue: shouldContinue) else {
            throw NSError(domain: "PhotoBrowser.VideoPoster", code: 3, userInfo: [
                NSLocalizedDescriptionKey: L("读取视频轨道超时")
            ])
        }
        if let thrown { throw thrown }
        guard let result else {
            throw NSError(domain: "PhotoBrowser.VideoPoster", code: 4, userInfo: [
                NSLocalizedDescriptionKey: L("这个文件没有视频轨道")
            ])
        }
        return result
    }
}
