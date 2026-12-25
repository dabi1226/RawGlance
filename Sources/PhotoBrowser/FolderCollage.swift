import AppKit
import PhotoBrowserCore

/// Visible folders only. Child lists are read live; only the constituent thumbnails persist.
/// A fresh process can rebuild a collage from four local cache hits instead of four originals.
final class FolderPreviewProvider {
    static let shared = FolderPreviewProvider()
    struct Preview { let image: CGImage; let imageCount: Int }
    private struct Entry { let preview: Preview?; let generation: Int; var used: UInt64 }
    private struct Request {
        let folder: URL
        let size: Int
        let generation: Int
        var callbacks: [AnyHashable: (Preview?) -> Void]
    }
    private static let sizeTiers = [128, 192, 288, 384, 576, 768, 1024, 1536]
    static func tieredQuadrant(_ requested: Int) -> Int {
        sizeTiers.first { $0 >= requested } ?? sizeTiers.last!
    }
    private let worker = DispatchQueue(label: "PhotoBrowser.folderPreview", qos: .userInitiated, attributes: .concurrent)
    private let disk: ThumbnailCache
    private let scan: (URL) throws -> [MediaItem]
    private let decode: (URL, Int) throws -> DecodedPreview
    private var cache: [String: Entry] = [:]
    private var requests: [String: Request] = [:]
    private var order: [String] = []
    private var running = Set<String>()
    private var generation = 0
    private var clock: UInt64 = 0
    private let lock = NSLock()
    private var live = Set<String>()
    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
    private let memoryBudget: Int
    private(set) var memoryHits = 0
    private(set) var diskHits = 0
    private(set) var sourceDecodes = 0
    private(set) var scans = 0
    var pendingCountForTesting: Int { requests.count }

    private let usesDefaultDecoder: Bool

    init(diskCache: ThumbnailCache = .shared, memoryBudget: Int = 256 * 1024 * 1024,
         scan: @escaping (URL) throws -> [MediaItem] = FolderPreviewProvider.pictures,
         decode: ((URL, Int) throws -> DecodedPreview)? = nil) {
        disk = diskCache
        self.memoryBudget = memoryBudget
        self.scan = scan
        self.usesDefaultDecoder = decode == nil
        self.decode = decode ?? { url, edge in
            let res = try ThumbnailDecoder.decode(url: url, maxPixelSize: edge, satisfies: edge)
            return DecodedPreview(image: res.image)
        }
        pressure.setEventHandler { [weak self] in self?.cache.removeAll() }
        pressure.resume()
    }
    deinit { pressure.cancel() }
    func reset() {
        precondition(Thread.isMainThread)
        generation += 1; requests.removeAll(); order.removeAll(); synchronize()
        // Running filesystem calls keep their slots until they return. Never clear this set
        // and accidentally admit three additional jobs at every navigation.
    }
    func setVisibleFolders(_ folders: Set<URL>) {
        let paths = Set(folders.map { $0.standardizedFileURL.path })
        requests = requests.filter { paths.contains($0.value.folder.standardizedFileURL.path) }
        order.removeAll { requests[$0] == nil }
        synchronize(); pump()
    }
    func request(folder: URL, quadrant: Int, subscriber: AnyHashable = UUID(),
                 completion: @escaping (Preview?) -> Void) {
        precondition(Thread.isMainThread)
        let size = Self.tieredQuadrant(quadrant)
        let cacheKey = "\(folder.standardizedFileURL.path)|\(size)"
        // A reused cell or a new zoom size supersedes that subscriber's old request.
        for key in Array(requests.keys) where requests[key]?.folder != folder || requests[key]?.size != size {
            requests[key]?.callbacks.removeValue(forKey: subscriber)
            if requests[key]?.callbacks.isEmpty == true { requests.removeValue(forKey: key) }
        }
        order.removeAll { requests[$0] == nil }; synchronize()
        clock += 1
        if var hit = cache[cacheKey], hit.generation == generation {
            hit.used = clock; cache[cacheKey] = hit; completion(hit.preview); return
        }
        let key = "\(generation)|\(cacheKey)"
        if requests[key] != nil { requests[key]?.callbacks[subscriber] = completion; return }
        requests[key] = Request(folder: folder, size: size, generation: generation, callbacks: [subscriber: completion])
        order.append(key); synchronize(); pump()
    }
    private func synchronize() {
        lock.lock(); live = Set(requests.keys); lock.unlock()
    }
    private func needed(_ key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }; return live.contains(key)
    }
    private func pump() {
        let limit = running.contains { !needed($0) } ? 3 : 2
        for key in order where running.count < limit && !running.contains(key) {
            guard let request = requests[key] else { continue }
            running.insert(key)
            worker.async { [weak self] in
                guard let self else { return }
                var memory = 0; var hits = 0; var decodes = 0; var didScan = false
                let preview: Preview? = autoreleasepool {
                    guard self.needed(key) else { return nil }
                    didScan = true
                    guard let children = try? self.scan(request.folder), self.needed(key) else { return nil }
                    // A stable spread from the live sample keeps the four photos unchanged across
                    // sizes and launches, making already generated child thumbnails reusable.
                    let chosen = children.sorted { Self.rank($0.url.path) < Self.rank($1.url.path) }
                    var images: [CGImage] = []
                    for item in chosen where images.count < 4 {
                        guard self.needed(key) else { return nil }
                        let stamp = (size: item.size, modified: item.modifiedInterval)
                        // Keep a large constituent once so zooming a folder tile or opening its
                        // pictures reuses the same pixels, regardless of the collage's tier.
                        let edge = ThumbnailTier.large.pixels
                        let cacheKey = ThumbnailCache.Key(url: item.url, pixelSize: edge, stamp: stamp)
                        if let hit = ThumbnailMemoryStore.shared.preview(url: item.url, version: stamp, edge: edge) {
                            memory += 1; images.append(hit.image); continue
                        }
                        if let hit = self.disk.image(for: cacheKey), !hit.isQuick {
                            hits += 1; images.append(hit.image)
                            ThumbnailMemoryStore.shared.store(DecodedPreview(image: hit.image), url: item.url, version: stamp, edge: edge)
                            continue
                        }
                        guard self.needed(key) else { return nil }
                        let decoded: DecodedPreview?
                        if self.usesDefaultDecoder {
                            decoded = (try? ThumbnailDecoder.decode(
                                url: item.url, maxPixelSize: edge,
                                readBudget: ThumbnailDecoder.networkReadBudget,
                                satisfies: edge, knownFileSize: item.size,
                                shouldContinue: { [weak self] in self?.needed(key) == true }
                            )).map { DecodedPreview(image: $0.image) }
                        } else {
                            decoded = try? self.decode(item.url, edge)
                        }
                        guard let decoded, self.needed(key) else { continue }
                        decodes += 1
                        images.append(decoded.image)
                        ThumbnailMemoryStore.shared.store(decoded, url: item.url, version: stamp, edge: edge)
                        self.disk.store(.init(url: item.url, pixelSize: edge, image: decoded.image,
                            fileSize: stamp.size, modified: stamp.modified))
                    }
                    guard self.needed(key), let image = Self.compose(images: images, pixelSize: request.size) else { return nil }
                    return Preview(image: image, imageCount: images.count)
                }
                DispatchQueue.main.async {
                    self.running.remove(key)
                    self.memoryHits += memory; self.diskHits += hits; self.sourceDecodes += decodes
                    if didScan { self.scans += 1 }
                    if let current = self.requests.removeValue(forKey: key), current.generation == self.generation {
                        self.clock += 1
                        let cacheKey = "\(current.folder.standardizedFileURL.path)|\(current.size)"
                        self.cache[cacheKey] = Entry(preview: preview, generation: self.generation, used: self.clock)
                        self.trim()
                        current.callbacks.values.forEach { $0(preview) }
                    }
                    self.order.removeAll { self.requests[$0] == nil }
                    self.synchronize(); self.pump()
                }
            }
        }
    }
    /// Stop after eight actual still-image entries, without recursively scanning descendants.
    ///
    /// 走 `MediaEnumerator.sample` 而不是 `FileManager.enumerator`：后者每个条目都要单独问一次
    /// 属性（等于一次 stat），而前者用 `getattrlistbulk` 批量拿，并且**拿够八张就停**。
    /// 实测日期目录（上千个文件）这一项从 3.1 秒降到几毫秒。
    /// Stop after up to eight still-image entries, without recursively scanning descendants.
    ///
    /// 在 `RAW + JPG` 双格式目录里，同一批 `getattrlistbulk`（256 KiB 一批就是几百项）取前 16 个候选，
    /// 如果里面已经有够用的普通静态图（`.image`），优先拿普通图做拼贴，避开几十兆的 RAW；
    /// 纯 RAW 目录照旧取 RAW，并由 `RawPreviewExtractor` 只读 ~512 KiB 内嵌预览完成合成。
    static func pictures(in folder: URL) throws -> [MediaItem] {
        let sampled = try MediaEnumerator.sample(folder, count: 16)
        let regularImages = sampled.filter { $0.kind == .image }
        if regularImages.count >= 4 {
            return Array(regularImages.prefix(8))
        }
        return Array(sampled.prefix(8))
    }
    private static func rank(_ path: String) -> UInt64 {
        path.utf8.reduce(14695981039346656037) { ($0 ^ UInt64($1)) &* 1099511628211 }
    }
    static func compose(images: [CGImage], pixelSize: Int) -> CGImage? {
        guard !images.isEmpty else { return nil }
        let side = pixelSize * 2
        guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        for slot in 0..<4 {
            let image = images[slot % images.count]
            let rect = CGRect(x: (slot % 2) * pixelSize, y: (slot / 2) * pixelSize, width: pixelSize, height: pixelSize)
            context.saveGState(); context.clip(to: rect)
            context.draw(image, in: filled(image, into: rect)); context.restoreGState()
        }
        return context.makeImage()
    }
    static func filled(_ image: CGImage, into frame: CGRect) -> CGRect {
        let scale = max(frame.width / CGFloat(image.width), frame.height / CGFloat(image.height))
        let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        return CGRect(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2, width: size.width, height: size.height)
    }
    private func trim() {
        var cost = cache.values.reduce(0) { $0 + ($1.preview.map { $0.image.bytesPerRow * $0.image.height } ?? 0) }
        for (key, entry) in cache.sorted(by: { $0.value.used < $1.value.used }) {
            guard cost > memoryBudget || cache.count > 384 else { break }
            cost -= entry.preview.map { $0.image.bytesPerRow * $0.image.height } ?? 0
            cache.removeValue(forKey: key)
        }
    }
}
