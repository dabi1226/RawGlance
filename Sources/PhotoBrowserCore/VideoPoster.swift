import AVFoundation
import CoreGraphics
import Foundation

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

    public var hasDuration: Bool { duration.isFinite && duration > 0 }

    /// `8:42`, or `1:02:03` past the hour. Empty when the length is unknown.
    public var durationText: String { VideoPosterInfo.durationText(of: duration) }

    public static func durationText(of seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "" }
        let total = Int(seconds.rounded())
        let hours = total / 3600
        let minutes = (total / 60) % 60
        let remainder = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, remainder)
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
    private var latestKeyByPath: [String: NSString] = [:]
    private var waiting: [NSString: [(VideoPosterInfo?) -> Void]] = [:]
    /// Files whose header could not be read at all, so a folder of broken videos does not retry
    /// every time a cell is reused.
    private var unreadable = Set<NSString>()

    /// Tests and the settings page replace the shared store; the default keeps a poster-sized
    /// window of decoded frames in memory, since the disk cache holds the tiles anyway.
    public init(memoryBudget: Int = 128 * 1024 * 1024) {
        cache.totalCostLimit = memoryBudget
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
    public func cachedInfo(for url: URL, stamp: (size: Int64, modified: TimeInterval)? = nil) -> VideoPosterInfo? {
        let path = url.standardizedFileURL.path
        let key: NSString?
        if let stamp {
            key = Self.makeKey(path: path, stamp: stamp)
        } else {
            lock.lock()
            key = latestKeyByPath[path]
            lock.unlock()
        }
        guard let key else { return nil }
        return cache.object(forKey: key)?.info
    }

    /// Length and picture size, answered on the main queue. Concurrent asks for one file share a
    /// single read; never stats the file on the caller's thread when `stamp` is omitted.
    public func info(for url: URL, stamp: (size: Int64, modified: TimeInterval)? = nil,
                     completion: @escaping (VideoPosterInfo?) -> Void) {
        guard MediaKind.isNativelyPlayable(videoExtension: url.pathExtension) else {
            completion(nil)
            return
        }
        let path = url.standardizedFileURL.path
        if let stamp {
            enqueueInfo(url: url, path: path, key: Self.makeKey(path: path, stamp: stamp), completion: completion)
            return
        }
        lock.lock()
        let remembered = latestKeyByPath[path]
        lock.unlock()
        if let remembered, let hit = cache.object(forKey: remembered) {
            completion(hit.info)
            return
        }
        queue.async { [weak self] in
            guard let self else { return }
            let resolved = ThumbnailCache.stamp(of: url)
            let key = Self.makeKey(path: path, stamp: resolved)
            if let hit = self.cache.object(forKey: key) {
                self.lock.lock()
                self.latestKeyByPath[path] = key
                self.lock.unlock()
                DispatchQueue.main.async { completion(hit.info) }
                return
            }
            self.lock.lock()
            if self.unreadable.contains(key) {
                self.lock.unlock()
                DispatchQueue.main.async { completion(nil) }
                return
            }
            if self.waiting[key] != nil {
                self.waiting[key]?.append(completion)
                self.lock.unlock()
                return
            }
            self.waiting[key] = [completion]
            self.lock.unlock()
            let info = try? VideoPosterStore.readInfo(url: url)
            self.publish(info, for: key, path: path)
        }
    }

    private func enqueueInfo(url: URL, path: String, key: NSString,
                             completion: @escaping (VideoPosterInfo?) -> Void) {
        if let hit = cache.object(forKey: key) { completion(hit.info); return }
        lock.lock()
        if unreadable.contains(key) { lock.unlock(); completion(nil); return }
        if waiting[key] != nil {
            waiting[key]?.append(completion)
            lock.unlock()
            return
        }
        waiting[key] = [completion]
        lock.unlock()
        queue.async { [weak self] in
            guard let self else { return }
            let info = try? VideoPosterStore.readInfo(url: url)
            self.publish(info, for: key, path: path)
        }
    }

    private func publish(_ info: VideoPosterInfo?, for key: NSString, path: String) {
        DispatchQueue.main.async {
            self.lock.lock()
            let callbacks = self.waiting.removeValue(forKey: key) ?? []
            if info == nil { self.unreadable.insert(key) }
            else { self.latestKeyByPath[path] = key }
            self.lock.unlock()
            if let info {
                self.store(info: info, image: nil, edge: 0, for: key, path: path)
            }
            for callback in callbacks { callback(info) }
        }
    }

    // MARK: - Poster frames

    /// A still frame from near the start of the video. Blocking: the thumbnail pipelines call it
    /// from their worker queue, and the answer is cached by file version and requested edge.
    public func poster(for url: URL, maxPixelSize: Int,
                       stamp: (size: Int64, modified: TimeInterval)? = nil,
                       shouldContinue: () -> Bool = { true }) throws -> Poster {
        guard shouldContinue() else { throw CancellationError() }
        let edge = max(1, maxPixelSize)
        let path = url.standardizedFileURL.path
        let key = Self.makeKey(path: path, stamp: stamp ?? ThumbnailCache.stamp(of: url))
        if let hit = cache.object(forKey: key), let image = hit.image, hit.edge >= edge {
            return Poster(image: image, info: hit.info, edge: hit.edge)
        }
        return try decode(url: url, path: path, edge: edge, key: key, shouldContinue: shouldContinue)
    }

    private func decode(url: URL, path: String, edge: Int, key: NSString, shouldContinue: () -> Bool) throws -> Poster {
        let fileExtension = url.pathExtension.lowercased()
        guard MediaKind.isNativelyPlayable(videoExtension: fileExtension) else {
            throw UnsupportedContainer(fileExtension: fileExtension)
        }
        let asset = AVURLAsset(url: url)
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
        let poster = Poster(image: image,
                            info: VideoPosterInfo(duration: duration,
                                                  pixelSize: CGSize(width: image.width, height: image.height)),
                            edge: edge)
        store(info: poster.info, image: image, edge: edge, for: key, path: path)
        return poster
    }

    private static func makeKey(path: String, stamp: (size: Int64, modified: TimeInterval)) -> NSString {
        "\(path)|\(stamp.size)|\(stamp.modified.bitPattern)" as NSString
    }

    private func store(info: VideoPosterInfo, image: CGImage?, edge: Int, for key: NSString, path: String) {
        lock.lock(); defer { lock.unlock() }
        latestKeyByPath[path] = key
        guard let existing = cache.object(forKey: key) else {
            cache.setObject(Entry(info: info, image: image, edge: edge), forKey: key,
                            cost: image.map { $0.bytesPerRow * $0.height } ?? 0)
            return
        }
        // Keep whichever entry carries the better picture; the information is the same file's.
        let keepsImage = existing.image != nil && existing.edge >= edge
        let merged = keepsImage ? existing : Entry(info: info, image: image ?? existing.image,
                                                   edge: image != nil ? edge : existing.edge)
        cache.setObject(merged, forKey: key, cost: merged.cost)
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
    private static func readInfo(url: URL) throws -> VideoPosterInfo {
        let asset = AVURLAsset(url: url)
        let duration = try VideoPosterStore.loadDuration(asset)
        let track = try? VideoPosterStore.loadFirstVideoTrack(asset)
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
    private static func loadFirstVideoTrack(_ asset: AVURLAsset) throws -> (AVAssetTrack, CGSize) {
        var result: (AVAssetTrack, CGSize)?
        var thrown: Error?
        let semaphore = DispatchSemaphore(value: 0)
        Task {
            do {
                if let track = try await asset.loadTracks(withMediaType: .video).first {
                    let natural = try await track.load(.naturalSize)
                    let transform = try await track.load(.preferredTransform)
                    let rect = CGRect(origin: .zero, size: natural).applying(transform)
                    result = (track, CGSize(width: abs(rect.width), height: abs(rect.height)))
                }
            } catch {
                thrown = error
            }
            semaphore.signal()
        }
        guard semaphore.wait(timeout: .now() + 15) == .success else {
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
