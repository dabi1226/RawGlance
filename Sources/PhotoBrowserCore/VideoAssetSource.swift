import AVFoundation
import Foundation

/// Owns the lifetime of the AVFoundation asset and its optional byte provider.
/// The player, time badge and poster use the same interface for local and remote media.
public final class VideoAssetSource: @unchecked Sendable {
    public enum Purpose { case playback, poster }
    public let asset: AVURLAsset
    private let stream: SSHVideoStream?

    public init(url: URL, version: MediaVersion, purpose: Purpose) throws {
        if url.isFileURL {
            asset = AVURLAsset(url: url)
            stream = nil
            return
        }
        let remote = try SSHVideoStream(url: url, version: version, purpose: purpose)
        asset = AVURLAsset(url: remote.resource, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
        // AVAssetResourceLoader holds its delegate weakly.
        stream = remote
        asset.resourceLoader.setDelegate(remote, queue: remote.queue)
    }

    public var readError: Error? { stream?.readError }

    /// A read can fail after AVPlayerItem has become ready, including during
    /// a seek. Deliver the original transport error rather than a stalled UI.
    public func onReadFailure(_ handler: @escaping (Error) -> Void) {
        stream?.onReadFailure(handler)
    }

    public func setMemoryPressure(_ level: MemoryPressureLevel) {
        stream?.setMemoryPressure(level)
    }

    public func cancelLoading() {
        stream?.invalidate()
        asset.cancelLoading()
    }

    public func makePlayer() throws -> AVPlayer {
        if let error = readError { throw error }
        let item = AVPlayerItem(asset: asset)
        if stream != nil { item.preferredForwardBufferDuration = 1.5 }
        let player = AVPlayer(playerItem: item)
        if stream != nil { player.automaticallyWaitsToMinimizeStalling = false }
        return player
    }

    deinit { stream?.invalidate() }
}

/// Only the private URL of the selected movie is served. References embedded
/// in a container cannot ask the SSH session to open a second file.
final class SSHVideoStream: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "RawGlance.video.requests", qos: .userInitiated)
    let resource: URL
    private let io = DispatchQueue(label: "RawGlance.video.read", qos: .userInitiated)
    private let contentType: String
    private let file: SSHFileRequest
    private let connection: SSHLibraryConnection
    private let blockSize: Int
    private let normalLimit: Int
    private var blockLimit: Int
    private let lock = NSLock()
    private var invalidated = false
    private var failure: Error?

    /// The delegate queue owns all AVFoundation requests and buffered bytes.
    /// Only a cancellable read of one block crosses to the I/O queue.
    private final class Read {
        let start: Int
        private let lock = NSLock()
        private var cancelled = false
        init(start: Int) { self.start = start }
        func cancel() { lock.withLock { cancelled = true } }
        var active: Bool { lock.withLock { !cancelled } }
    }

    private var pending = [AVAssetResourceLoadingRequest]()
    private var reading: Read?
    private var blocks = [Int: Data]()
    private var recency = [Int]()
    private var scheduled = false
    private var failureHandler: ((Error) -> Void)?

    init(url: URL, version: MediaVersion, purpose: VideoAssetSource.Purpose) throws {
        let ext = url.pathExtension.lowercased()
        guard let relative = url.sshRelativePath, !relative.isEmpty,
              MediaKind.isNativelyPlayable(videoExtension: ext) else { throw SSHLibraryError.unavailable }
        switch ext {
        case "mov", "qt": contentType = AVFileType.mov.rawValue
        case "m4v": contentType = AVFileType.m4v.rawValue
        default: contentType = AVFileType.mp4.rawValue
        }
        // No path, SSH host or reusable cache identity is exposed to AVFoundation.
        resource = URL(string: "rawglance-video://\(UUID().uuidString.lowercased())/media.\(ext)")!
        file = try SSHFileRequest(relative: relative, version: version)
        connection = try SSHLibraryStore.shared.connection(for: url)
        blockSize = purpose == .playback ? 512 * 1024 : 256 * 1024
        // A 4K player can reread its first GOP after startup or audio probing.
        // Retain at most 48 MiB for the open movie and 1 MiB per poster.
        normalLimit = purpose == .playback ? 96 : 4
        blockLimit = normalLimit
        super.init()
    }

    var readError: Error? {
        if let error = lock.withLock({ failure }) { return error }
        if connection.isStopped { return SSHLibraryError.removed }
        return lock.withLock { invalidated } ? CancellationError() : nil
    }

    func onReadFailure(_ handler: @escaping (Error) -> Void) {
        queue.async {
            if let error = self.readError {
                if !(error is CancellationError) { handler(error) }
            } else {
                self.failureHandler = handler
            }
        }
    }

    func setMemoryPressure(_ level: MemoryPressureLevel) {
        queue.async {
            switch level {
            case .normal: self.blockLimit = self.normalLimit
            case .warning: self.blockLimit = min(self.normalLimit, 16)
            case .critical: self.blockLimit = min(self.normalLimit, 2)
            }
            self.trim()
        }
    }

    private func trim() {
        while recency.count > blockLimit { blocks.removeValue(forKey: recency.removeFirst()) }
    }

    func invalidate() {
        let close = lock.withLock { () -> Bool in
            guard !invalidated else { return false }
            invalidated = true
            return true
        }
        if close { queue.async { self.terminate(CancellationError()) } }
    }

    private func terminate(_ error: Error) {
        lock.withLock { if failure == nil { failure = error } }
        reading?.cancel()
        reading = nil
        blocks.removeAll()
        recency.removeAll()
        let abandoned = pending
        pending.removeAll()
        let notify = failureHandler
        failureHandler = nil
        if !(error is CancellationError) { notify?(error) }
        for request in abandoned where !request.isCancelled && !request.isFinished {
            request.finishLoading(with: error)
        }
    }

    /// AVFoundation can ask for Int.max bytes or for a range extending past
    /// EOF. Clamp by subtraction before adding, including after a partial reply.
    static func range(offset: Int64, current: Int64, length: Int, toEnd: Bool, size: Int64) throws -> Range<Int> {
        guard offset >= 0, offset <= size, current >= offset, length >= 0 else { throw SSHLibraryError.protocolFailure }
        let end = toEnd ? size : offset + min(Int64(length), size - offset)
        guard current <= end else { throw SSHLibraryError.protocolFailure }
        return Int(current)..<Int(end)
    }

    private func range(_ data: AVAssetResourceLoadingDataRequest) throws -> Range<Int> {
        try Self.range(offset: data.requestedOffset, current: data.currentOffset, length: data.requestedLength,
                       toEnd: data.requestsAllDataToEndOfResource, size: file.size)
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard request.request.url == resource else { return false }
        if let error = readError {
            request.finishLoading(with: error)
            return true
        }
        if let info = request.contentInformationRequest {
            info.contentType = contentType
            info.contentLength = file.size
            info.isByteRangeAccessSupported = true
            // This is a complete, seekable file, not a progressively produced
            // stream. Let the decoder request sample ranges instead of starting
            // a speculative download to EOF alongside each random read.
            info.isEntireLengthAvailableOnDemand = true
        }
        if request.dataRequest == nil {
            request.finishLoading()
        } else {
            pending.append(request)
            schedule()
        }
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        pending.removeAll { $0 === request }
        // A new seek may already want the same block. In that case let a single
        // read serve it. Otherwise let the new position take over immediately.
        if let reading, !pending.contains(where: {
            guard let data = $0.dataRequest else { return false }
            return data.currentOffset >= reading.start && data.currentOffset - Int64(reading.start) < blockSize
        }) {
            reading.cancel()
            self.reading = nil
        }
        schedule()
    }

    private func schedule() {
        guard !scheduled, reading == nil, !pending.isEmpty else { return }
        scheduled = true
        queue.async {
            self.scheduled = false
            self.advance()
        }
    }

    private func advance() {
        guard reading == nil, !pending.isEmpty else { return }
        if let error = readError { terminate(error); return }
        let request = pending.removeFirst()
        guard !request.isCancelled, !request.isFinished, let data = request.dataRequest else {
            schedule()
            return
        }
        do {
            let wanted = try range(data)
            guard !wanted.isEmpty else {
                request.finishLoading()
                schedule()
                return
            }
            let start = wanted.lowerBound / blockSize * blockSize
            guard let bytes = blocks[start] else {
                pending.insert(request, at: 0)
                fetch(start: start)
                return
            }
            recency.removeAll { $0 == start }
            recency.append(start)
            let lower = wanted.lowerBound - start
            let count = min(wanted.count, bytes.count - lower)
            guard count > 0 else { throw SSHLibraryError.protocolFailure }
            data.respond(with: bytes.subdata(in: lower..<(lower + count)))
            if count == wanted.count {
                request.finishLoading()
            } else {
                // Yield between blocks to process cancellations and interleaved
                // header, tail-index and seek requests from the decoder.
                pending.append(request)
            }
        } catch {
            request.finishLoading(with: error)
        }
        schedule()
    }

    private func fetch(start: Int) {
        let read = Read(start: start)
        reading = read
        let length = min(blockSize, Int(file.size) - start)
        io.async { [weak self, connection, file] in
            func needed() -> Bool {
                guard let self else { return false }
                return read.active && self.readError == nil
            }
            let result = Result {
                try connection.perform(needed: needed) { channel in
                    try channel.read(file, start: start, length: length, needed: needed)
                }
            }
            self?.queue.async { [weak self] in
                guard let self, self.reading === read else { return }
                self.reading = nil
                if let error = self.readError { self.terminate(error); return }
                do {
                    let bytes = try result.get()
                    guard bytes.count == length else { throw SSHLibraryError.protocolFailure }
                    self.blocks[start] = bytes
                    self.recency.append(start)
                    self.trim()
                    self.schedule()
                } catch {
                    self.terminate(error)
                }
            }
        }
    }
}
