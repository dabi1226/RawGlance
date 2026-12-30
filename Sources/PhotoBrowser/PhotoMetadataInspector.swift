import Foundation
import PhotoBrowserCore

/// 仅用于用户明确要求的补读。日常缩略图和筛选均不走这条读取原件的路径。
enum PhotoMetadataInspector {
    static let batchSize = 24

    static func read(items: [MediaItem], cancelled: @escaping () -> Bool) throws -> [(MediaItem, PhotoMetadata)] {
        precondition(!Thread.isMainThread)
        guard !cancelled() else { throw CancellationError() }
        let photos = items.filter(\.isPhoto)
        guard !photos.isEmpty else { return [] }
        let properties: [String: PhotoMetadata]
        let local = photos.filter { $0.url.isFileURL }
        if ExifTool.isAvailable && !local.isEmpty {
            properties = try readBatch(local, cancelled: cancelled)
        } else {
            properties = [:]
        }

        var verified: [(MediaItem, PhotoMetadata)] = []
        for item in photos {
            guard !cancelled() else { throw CancellationError() }
            if item.url.isSSHLibrary {
                let info = try SSHLibraryStore.shared.withOriginal(item.url, version: item.version, needed: { !cancelled() }) {
                    local -> PhotoMetadata? in
                    if ExifTool.isAvailable {
                        let data = try ExifTool.inspectionData(for: [local], cancelled: cancelled)
                        let values = try ExifTool.inspectionMetadata(from: data, cancelled: cancelled)
                        if let tags = values[local.path] { return tags }
                    }
                    return ThumbnailDecoder.metadataForInspection(of: local) { !cancelled() }
                }
                if let info { verified.append((item, info)) }
                continue
            }
            // 未安装 ExifTool、个别格式无法解析时用系统解析器。有效的空记录不重复读。
            let info = properties[item.url.path] ?? ThumbnailDecoder.metadataForInspection(of: item.url) { !cancelled() }
            guard !cancelled() else { throw CancellationError() }
            guard let info else { continue }
            let stamp = ThumbnailCache.stamp(of: item.url)
            guard item.version.matches(stamp) else { continue }
            verified.append((item, info))
        }
        return verified
    }

    private static func readBatch(_ items: [MediaItem],
                                  cancelled: @escaping () -> Bool) throws -> [String: PhotoMetadata] {
        let data = try ExifTool.inspectionData(for: items.map(\.url), cancelled: cancelled)
        guard !cancelled() else { throw CancellationError() }
        return try ExifTool.inspectionMetadata(from: data, cancelled: cancelled)
    }
}

extension MediaItem {
    var isPhoto: Bool { !isDirectory && (kind == .image || kind == .raw) }
    var canHavePhotoMetadata: Bool { isPhoto || (kind == .video && !isDirectory && url.isFileURL && url.pathExtension.lowercased() == "mov") }
}

extension PhotoMetadata {
    var needsInspection: Bool { !inspected && (camera == nil || lens == nil || date == nil) }
}

/// Synchronous filesystem calls can remain blocked after cancellation. Keep
/// them off Swift's cooperative executor, with separate limits for slow EXIF
/// processes and short path checks. Never wait for a blocked syscall to cancel
/// the Swift caller, and never release a worker slot until that syscall returns.
enum MediaFileWork {
    private static func queue(_ name: String, limit: Int) -> OperationQueue {
        let q = OperationQueue()
        q.name = name
        q.qualityOfService = .userInitiated
        q.maxConcurrentOperationCount = limit
        return q
    }
    private static let paths = queue("RawGlance.pathChecks", limit: 4)
    private static let metadata = queue("RawGlance.liveMetadata", limit: 2)

    private final class Ticket<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        private var continuation: CheckedContinuation<Value, Error>?

        var isCancelled: Bool { lock.withLock { cancelled } }

        func install(_ value: CheckedContinuation<Value, Error>) -> Bool {
            lock.withLock {
                guard !cancelled else { return false }
                continuation = value
                return true
            }
        }

        func finish(_ result: Result<Value, Error>, cancelling: Bool = false) {
            let target = lock.withLock {
                if cancelling { cancelled = true }
                defer { continuation = nil }
                return continuation
            }
            target?.resume(with: result)
        }
    }

    static func read<Value>(metadataRead: Bool = false,
                            _ action: @escaping @Sendable (@escaping () -> Bool) throws -> Value) async throws -> Value {
        let ticket = Ticket<Value>()
        let worker = metadataRead ? metadata : paths
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard ticket.install(continuation) else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                worker.addOperation {
                    guard !ticket.isCancelled else { return }
                    ticket.finish(Result { try action { ticket.isCancelled } })
                }
            }
        } onCancel: {
            ticket.finish(.failure(CancellationError()), cancelling: true)
        }
    }
}
