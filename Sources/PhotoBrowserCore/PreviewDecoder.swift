import Foundation
import CoreGraphics
import ImageIO
import Darwin
import UniformTypeIdentifiers

/// A file-backed ImageIO source for network photos. URL-based decoding can
/// memory-map the whole RAW and keep faulting in pages long after dismissal.
/// Serve only the ranges ImageIO requests, checking demand between reads.
final class PreviewFile {
    /// The decode worker receives a descriptor, never the original path.
    /// Preserve just the format information needed by the two special cases.
    enum Format: String {
        case auto, tiff, arw

        init(url: URL) {
            switch url.pathExtension.lowercased() {
            case "arw": self = .arw
            case "tif", "tiff": self = .tiff
            default: self = .auto
            }
        }

        func sourceOptions(header: Data) -> CFDictionary {
            var options: [CFString: Any] = [kCGImageSourceShouldCache: false]
            // Without a filename ImageIO can open Sony RAW as a generic TIFF
            // with no usable primary image. Never force a renamed JPEG down this path.
            if self == .arw,
               header.starts(with: [0x49, 0x49, 0x2a, 0]) || header.starts(with: [0x4d, 0x4d, 0, 0x2a]),
               let type = UTType(filenameExtension: "arw", conformingTo: .rawImage) {
                options[kCGImageSourceTypeIdentifierHint] = type.identifier as CFString
            }
            return options as CFDictionary
        }
    }

    let fd: Int32
    let format: Format
    let length: Int
    let needed: () -> Bool
    private let lock = NSLock()
    private var error: Error?
    private let byteLimit: Int
    private(set) var bytesRead = 0
    private var prefix = Data()
    private var jpegEnd: Int?
    private var completeScan = false

    convenience init(url: URL, byteLimit: Int = Int.max, needed: @escaping () -> Bool) throws {
        guard needed() else { throw CancellationError() }
        guard url.isFileURL else { throw CocoaError(.fileReadInvalidFileName) }
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        try self.init(taking: descriptor, format: Format(url: url), byteLimit: byteLimit, needed: needed)
    }

    init(taking descriptor: Int32, format: Format = .auto, byteLimit: Int, needed: @escaping () -> Bool) throws {
        guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        var info = stat()
        guard needed() else { close(descriptor); throw CancellationError() }
        guard fstat(descriptor, &info) == 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            close(descriptor)
            throw POSIXError(code)
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else {
            close(descriptor)
            throw CocoaError(.fileReadUnknown)
        }
        guard info.st_size <= MediaLimits.photoBytes else {
            close(descriptor)
            throw MediaLimits.Limit.photo
        }
        fd = descriptor
        self.format = format
        self.byteLimit = byteLimit
        length = Int(info.st_size)
        self.needed = needed
    }

    deinit { close(fd) }

    /// Called before creating the provider. Ordinary photos reuse these bytes
    /// instead of fetching the beginning of the file again.
    func readPrefix(upTo limit: Int) throws -> Data {
        if prefix.count >= min(limit, length) { try check(); return prefix }
        let data = try bytes(at: 0, count: min(limit, length))
        prefix = data
        return data
    }

    func inspectHeader() throws -> Bool {
        try ThumbnailDecoder.needsIsolation(header: readPrefix(upTo: ThumbnailDecoder.networkReadBudget))
    }

    func provider() throws -> CGDataProvider {
        var callbacks = CGDataProviderDirectCallbacks(version: 0, getBytePointer: nil,
            releaseBytePointer: nil, getBytesAtPosition: { context, buffer, offset, count in
                guard let context else { return 0 }
                let file = Unmanaged<PreviewFile>.fromOpaque(context).takeUnretainedValue()
                let n = file.read(into: buffer, offset: offset, count: count)
                file.observeScan(in: buffer, count: n, offset: Int(offset))
                return n
            }, releaseInfo: { context in
                if let context { Unmanaged<PreviewFile>.fromOpaque(context).release() }
            })
        let retained = Unmanaged.passRetained(self)
        guard let provider = CGDataProvider(directInfo: retained.toOpaque(), size: off_t(length),
                                            callbacks: &callbacks) else {
            retained.release()
            throw CocoaError(.fileReadUnknown)
        }
        return provider
    }

    func check() throws {
        guard needed() else { throw CancellationError() }
        if let error = lock.withLock({ error }) { throw error }
    }

    private func observeScan(in buffer: UnsafeMutableRawPointer, count: Int, offset: Int) {
        guard count > 1, ThumbnailDecoder.isJPEG(prefix),
              let end = ImageIntegrity.lastJPEGEnd(UnsafeRawBufferPointer(start: buffer, count: count)) else { return }
        let absolute = offset + end
        // ICC and Exif segments may span more than the cached prefix. Use
        // the supplied bytes synchronously, without retaining the buffer.
        let valid = absolute == length || (offset == 0 && ImageIntegrity.validJPEGEnd(
            end, length: length, header: Data(bytesNoCopy: buffer, count: count, deallocator: .none)))
        lock.withLock {
            jpegEnd = max(jpegEnd ?? 0, absolute)
            if valid { completeScan = true }
        }
    }

    func completeJPEG() throws -> Bool {
        let (complete, end) = lock.withLock { (completeScan, jpegEnd) }
        if complete || ImageIntegrity.validJPEGEnd(end, length: length, header: prefix) { return true }
        // ImageIO may split the metadata or skip the last two bytes.
        if length >= 2, try bytes(at: length - 2, count: 2).elementsEqual([0xff, 0xd9]) { return true }
        guard let end, end > prefix.count else { return false }
        let header = try bytes(at: 0, count: min(end, 2 * 1024 * 1024))
        return ImageIntegrity.validJPEGEnd(end, length: length, header: header)
    }

    func bytes(at offset: Int, count: Int) throws -> Data {
        try check()
        guard offset >= 0, count > 0, count <= 32 * 1024 * 1024, offset <= length - count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var data = Data(count: count)
        let readCount = data.withUnsafeMutableBytes { p -> Int in
            guard let base = p.baseAddress else { return 0 }
            return read(into: base, offset: off_t(offset), count: count)
        }
        try check()
        guard readCount == count else { throw CocoaError(.fileReadCorruptFile) }
        return data
    }

    private func read(into buffer: UnsafeMutableRawPointer, offset: off_t, count: Int) -> Int {
        guard offset >= 0, offset < length, lock.withLock({ error == nil }) else { return 0 }
        let limit = min(count, length - Int(offset))
        var done = 0
        if offset < prefix.count, needed() {
            done = min(limit, prefix.count - Int(offset))
            prefix.copyBytes(to: buffer.assumingMemoryBound(to: UInt8.self), from: Int(offset)..<(Int(offset) + done))
        }
        while done < limit {
            guard needed() else { return 0 }
            let size = min(128 * 1024, limit - done)
            guard lock.withLock({
                guard error == nil, size <= byteLimit - bytesRead else {
                    if error == nil { error = MediaLimits.Limit.readBudget }
                    return false
                }
                bytesRead += size
                return true
            }) else { return 0 }
            let n = pread(fd, buffer.advanced(by: done), size, offset + off_t(done))
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else {
                let code = n == 0 ? POSIXErrorCode.EIO : POSIXErrorCode(rawValue: errno) ?? .EIO
                lock.withLock { error = POSIXError(code) }
                return 0
            }
            done += n
        }
        return done
    }
}

public final class DecodedPreview {
    public let image: CGImage
    public var cost: Int { image.bytesPerRow * image.height + (detail?.retainedBytes ?? 0) }
    /// The grid can show an embedded preview while it waits for a higher resolution image.
    public let isQuick: Bool

    public let metadata: PhotoMetadata?
    /// ImageIO's original raster size, after orientation. A thumbnail or
    /// converted preview alone cannot tell us the dimensions of its source.
    public let sourcePixelSize: CGSize?
    public let detail: DNGDetail?

    public init(image: CGImage, isQuick: Bool = false, metadata: PhotoMetadata? = nil, sourcePixelSize: CGSize? = nil,
                detail: DNGDetail? = nil) {
        self.detail = detail
        self.metadata = metadata
        self.sourcePixelSize = sourcePixelSize
        self.image = image
        self.isQuick = isQuick
    }
}

public enum PreviewDecoder {
    /// Very large TIFF-based raws can take gigabytes of scratch space even for
    /// a small output. Use the camera/editor's rendered frame for initial display.
    static func largeRawPreview(url: URL, maxPixelSize: Int, network: Bool, remote: MediaItem? = nil,
                                shouldContinue: () -> Bool) throws -> DecodedPreview? {
        guard url.pathExtension.lowercased() == "dng" else { return nil }
        let edge = min(MediaLimits.previewSide, maxPixelSize)
        var detail: DNGDetail?
        let result: ThumbnailResult?
        if let remote {
            result = try RawPreviewExtractor.extract(remote, store: .shared, maxPixelSize: edge, minimumEdge: 320,
                largeDetailOnly: true, onTiledDNG: { detail = $0 }, shouldContinue: shouldContinue)
        } else {
            result = try RawPreviewExtractor.extract(url: url, maxPixelSize: edge, minimumEdge: 320, network: network,
                largeDetailOnly: true, onTiledDNG: { detail = $0 }, shouldContinue: shouldContinue)
        }
        guard let hit = result else { return nil }
        let original = hit.sourceDimensions.map { CGSize(width: $0.width, height: $0.height) }
        guard shouldContinue() else { throw CancellationError() }
        let improved = maxPixelSize > max(hit.image.width, hit.image.height)
            ? detail?.overviewImage(edge: maxPixelSize) : nil
        guard shouldContinue() else { throw CancellationError() }
        return DecodedPreview(image: improved ?? hit.image, isQuick: true, metadata: hit.metadata,
                              sourcePixelSize: original, detail: detail)
    }

    static func decodeNetwork(url: URL, maxPixelSize: Int, shouldContinue: @escaping () -> Bool) throws -> DecodedPreview {
        try load(url: url, edge: maxPixelSize, network: true, shouldContinue: shouldContinue)
    }

    public static func decode(url: URL, maxPixelSize: Int) throws -> DecodedPreview {
        try load(url: url, edge: maxPixelSize, network: false, shouldContinue: { true })
    }

    static func load(url: URL, edge: Int, network: Bool, shouldContinue: @escaping () -> Bool) throws -> DecodedPreview {
        try autoreleasepool {
            guard shouldContinue() else { throw CancellationError() }
            if let preview = try largeRawPreview(url: url, maxPixelSize: edge, network: network,
                                                 shouldContinue: shouldContinue) { return preview }
            return try readPrimary(url: url, edge: edge, network: network, thumbnail: false,
                                   shouldContinue: shouldContinue).preview
        }
    }

    /// Both RAW and oversized fallback routes must observe the same byte,
    /// cancellation and dimension checks. A provider detects the actual type
    /// even when a JPEG has been renamed to a camera extension.
    static func readPrimary(url: URL, edge: Int, network: Bool, thumbnail: Bool, alreadyInspected: Bool = false,
                            shouldContinue: @escaping () -> Bool) throws -> (preview: DecodedPreview, bytesRead: Int) {
        let limit = MediaLimits.readByteLimit(network: network, thumbnail: thumbnail)
        let file = try PreviewFile(url: url, byteLimit: limit, needed: shouldContinue)
        if network { _ = fcntl(file.fd, F_RDAHEAD, 0) }
        let ext = url.pathExtension.lowercased()
        var isolate = alreadyInspected || file.length > ThumbnailDecoder.maximumBufferedSourceBytes ||
            ThumbnailDecoder.rawExtensions.contains(ext) || file.format == .tiff
        if !isolate, ImageDecodeWorker.isAvailable, file.length > ThumbnailDecoder.networkReadBudget,
           ["jpg", "jpeg", "jpe", "jfif", "png"].contains(ext) {
            isolate = try file.inspectHeader()
        }
        if isolate, ImageDecodeWorker.isAvailable {
            return try ImageDecodeWorker.read(file: file, edge: edge, network: network, thumbnail: thumbnail)
        }
        return try readPrimary(file: file, edge: edge, network: network, thumbnail: thumbnail)
    }

    static func readPrimary(file: PreviewFile, edge: Int, network: Bool,
                            thumbnail: Bool) throws -> (preview: DecodedPreview, bytesRead: Int) {
        if file.format == .tiff, file.length > ThumbnailDecoder.maximumBufferedSourceBytes,
           let preview = try StripTIFF.decode(file, edge: edge, network: network, thumbnail: thumbnail) {
            return (preview, file.bytesRead)
        }
        let inspectARW = file.format == .arw && !thumbnail
        let header = try file.readPrefix(upTo: inspectARW ? 256 * 1024 : ThumbnailDecoder.networkReadBudget)
        guard try ImageIntegrity.consistent(header, length: file.length, read: file.bytes) else {
            throw failure(L("图片损坏或无法解码"))
        }
        if inspectARW, let photo = try RawPreviewExtractor.fullSizeARWPreview(head: header, file: file, edge: edge),
           let size = photo.sourceDimensions {
            try file.check()
            // Normalize to the worker's sRGB RGBA layout before releasing the JPEG.
            let pixels = try resize(image: photo.image, maxPixelSize: edge)
            try file.check()
            return (DecodedPreview(image: pixels.image, metadata: photo.metadata,
                sourcePixelSize: CGSize(width: size.width, height: size.height)), file.bytesRead)
        }
        let provider = try file.provider()
        let options = file.format.sourceOptions(header: header)
        guard let source = CGImageSourceCreateWithDataProvider(provider, options) else {
            try file.check()
            throw failure(L("无法读取图片（文件可能已移动或网络已断开）"))
        }
        try file.check()
        guard CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            try file.check()
            throw failure(L("图片损坏或无法解码"))
        }
        let type = CGImageSourceGetType(source) as String?
        if ImageDecodeWorker.isAvailable, ImageDecodeWorker.needsIsolation(properties, type: type) {
            return try ImageDecodeWorker.read(file: file, edge: edge, network: network, thumbnail: thumbnail)
        }
        let result = try decode(source: source, properties: properties, maxPixelSize: edge)
        try file.check()
        if type == "public.jpeg", try !file.completeJPEG() { throw failure(L("图片损坏或无法解码")) }
        guard let result else { throw failure(L("图片损坏或无法解码")) }
        return (result, file.bytesRead)
    }

    private static func decode(source: CGImageSource, properties: [CFString: Any], maxPixelSize: Int) throws -> DecodedPreview? {
        // Bound the output allocation even for square images at a high zoom level.
        guard properties[kCGImagePropertyPixelWidth] != nil,
              properties[kCGImagePropertyPixelHeight] != nil else { return nil }
        let type = CGImageSourceGetType(source) as String?
        _ = try MediaLimits.primarySize(properties, type: type)
        let original = sourcePixelSize(properties)
        let boundedEdge = min(max(1, maxPixelSize), maximumEdge(for: original))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: boundedEdge,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        guard MediaLimits.accepts(width: thumbnail.width, height: thumbnail.height, pixels: MediaLimits.previewPixels),
              type != "public.jpeg" || CGImageSourceGetStatus(source) == .statusComplete else { return nil }
        let metadata = PhotoMetadata(properties: properties)
        // Never retain a file provider on a frame drawn on the UI thread.
        let resized = try resize(image: thumbnail, maxPixelSize: boundedEdge)
        return DecodedPreview(image: resized.image, metadata: metadata, sourcePixelSize: original)
    }

    private static func sourcePixelSize(_ properties: [CFString: Any]) -> CGSize? {
        guard let (width, height) = MediaLimits.dimensions(properties) else { return nil }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        return (5...8).contains(orientation)
            ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }

    public static func maximumEdge(for size: CGSize?) -> Int {
        guard let size, size.width.isFinite, size.height.isFinite,
              size.width >= 1, size.height >= 1 else { return Int(sqrt(Double(MediaLimits.previewPixels))) }
        let ratio = max(size.width, size.height) / min(size.width, size.height)
        let cap = MediaLimits.previewSide(for: size)
        var edge = Int(min(CGFloat(cap), sqrt(CGFloat(MediaLimits.previewPixels) * ratio)))
        if edge * Int(ceil(CGFloat(edge) / ratio)) > MediaLimits.previewPixels { edge -= 1 }
        return edge
    }

    /// Independent storage prevents thumbnails from retaining the full preview bitmap.
    public static func resize(image: CGImage, maxPixelSize: Int) throws -> DecodedPreview {
        let edge = min(maximumEdge(for: CGSize(width: image.width, height: image.height)), max(1, maxPixelSize))
        let scale = min(1, Double(edge) / Double(max(image.width, image.height)))
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let bitmap = CGContext(data: nil, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        else { throw failure(L("无法生成预览")) }
        bitmap.interpolationQuality = .high
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let decoded = bitmap.makeImage() else { throw failure(L("无法生成预览")) }
        return DecodedPreview(image: decoded)
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "PhotoBrowser.Preview", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
