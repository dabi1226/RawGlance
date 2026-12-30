import Foundation
import CoreGraphics
import PhotoBrowserCore

/// One request per inspector or info panel. Recheck memory after the short
/// navigation pause so a wall/primary decode can satisfy the panel as well.
final class AuxiliaryPreview {
    typealias Reader = (MediaItem, Int, VolumeKind, @escaping () -> Bool) throws -> CGImage
    private static let local = queue("local")
    private static let remote = queue("network")
    private static func queue(_ label: String) -> OperationQueue {
        let q = OperationQueue()
        q.name = "RawGlance.auxiliary." + label
        q.maxConcurrentOperationCount = 2
        q.qualityOfService = .utility
        return q
    }

    private var operation: BlockOperation?
    var isPending: Bool { operation != nil }
    private let read: Reader
    private let disk: ThumbnailCache?

    init(disk: ThumbnailCache? = .shared, read: @escaping Reader = AuxiliaryPreview.decode) {
        self.disk = disk
        self.read = read
    }
    deinit { operation?.cancel() }

    func cancel() {
        operation?.cancel()
        operation = nil
    }

    func load(_ item: MediaItem, edge: Int, volume: VolumeKind,
              cached: @escaping () -> CGImage? = { nil }, completion: @escaping (CGImage?) -> Void) {
        precondition(Thread.isMainThread)
        cancel()
        let request = BlockOperation()
        operation = request
        let network = volume == .network || volume == .unknown
        DispatchQueue.main.asyncAfter(deadline: .now() + (network ? 0.25 : 0.10)) { [weak self, weak request] in
            guard let self, let request, self.operation === request else { return }
            if let hit = cached() ?? ThumbnailMemoryStore.shared.preview(
                url: item.url, version: item.version, edge: min(256, edge))?.image {
                self.operation = nil
                completion(hit)
                return
            }
            request.addExecutionBlock { [weak self, weak request, disk = self.disk, read = self.read] in
                guard let request, !request.isCancelled else { return }
                let hit = disk?.scaledWallImage(for: item, edge: edge)
                guard !request.isCancelled else { return }
                let cachedImage = hit?.isQuick == false ? hit?.image : nil
                let image = cachedImage ?? (try? read(item, edge, volume) { !request.isCancelled })
                guard !request.isCancelled else { return }
                let valid = cachedImage != nil || (image != nil && (item.url.isSSHLibrary || item.version.matches(ThumbnailCache.stamp(of: item.url))))
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.operation === request, !request.isCancelled else { return }
                    self.operation = nil
                    if valid, let image {
                        ThumbnailMemoryStore.shared.store(DecodedPreview(image: image), url: item.url,
                                                          version: item.version,
                                                          edge: min(edge, max(image.width, image.height)))
                    }
                    completion(valid ? image : nil)
                }
            }
            (network ? Self.remote : Self.local).addOperation(request)
        }
    }

    private static func decode(_ item: MediaItem, edge: Int, volume: VolumeKind,
                               needed: @escaping () -> Bool) throws -> CGImage {
        if item.kind == .video {
            return try VideoPosterStore.shared.poster(for: item.url, maxPixelSize: edge, stamp: item.version,
                                                       shouldContinue: needed).image
        }
        if item.url.isSSHLibrary {
            return try SSHLibraryStore.shared.thumbnail(item, edge: edge, needed: needed).image
        }
        let network = volume == .network || volume == .unknown
        return try ThumbnailDecoder.decode(url: item.url, maxPixelSize: edge,
            readBudget: network ? ThumbnailDecoder.networkReadBudget : ThumbnailDecoder.defaultReadBudget,
            satisfies: edge <= 256 ? 96 : edge, knownFileSize: item.size, network: network,
            shouldContinue: needed).image
    }
}
