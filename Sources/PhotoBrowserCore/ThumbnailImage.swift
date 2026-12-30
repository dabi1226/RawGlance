import Foundation
import CoreGraphics
import ImageIO
import zlib

/// Where a thumbnail's pixels came from, reported so the UI and tests can prove that a
/// cell did not pay for a full-file decode.
public enum ThumbnailSource: String {
    /// The JPEG's own EXIF thumbnail: decoded from the file header alone.
    case embedded
    /// The image header was complete inside the read budget and was downsampled in memory.
    case header
    /// The fallback that reads the whole file (most non-JPEG formats).
    case full
}

public struct ThumbnailResult {
    public let image: CGImage
    public let source: ThumbnailSource
    public let bytesRead: Int
    public let sourceDimensions: (width: Int, height: Int)?

    public let metadata: PhotoMetadata?

    public init(image: CGImage, source: ThumbnailSource, bytesRead: Int,
                sourceDimensions: (width: Int, height: Int)? = nil, metadata: PhotoMetadata? = nil) {
        self.image = image
        self.source = source
        self.bytesRead = bytesRead
        self.sourceDimensions = sourceDimensions
        self.metadata = metadata
    }
}

/// Bounded-read thumbnail decoding.
///
/// Reading a file's first few hundred kilobytes is enough for two things on nearly every
/// camera JPEG: the EXIF block, which usually embeds a ready-made 160×120…320×240 thumbnail,
/// and the JPEG header carrying the real dimensions. Network volumes charge per byte and per
/// round trip, so this turns a full-file transfer into one small sequential read.
/// The two sizes a picture is kept at, on disk and in memory.
///
/// Everything in the app asks for one of these two, never for an arbitrary number: a wall tile
/// downsamples the large one, a list row downsamples the small one, and the
/// single-photo view reads the original instead. Two fixed sizes mean one decode per file version
/// per size — the earlier behaviour, where every view and every density step asked for its own
/// pixel count, stored and decoded the same picture many times over.
public enum ThumbnailTier: String, CaseIterable, Sendable {
    /// Table rows and small folder previews. 512 is what makes a 512-point-wide row sharp on a 1× display
    /// and still sharp in a 256-point cell on a 2× one.
    case small
    /// The thumbnail wall, at every density: the smallest tile is 88 points, so 512 pixels would
    /// be enough there, but mixing two sizes inside one wall costs a second decode of every photo
    /// the moment the size changes.
    case large

    public var pixels: Int {
        switch self {
        case .small: return 512
        case .large: return 1536
        }
    }
}

public enum ThumbnailDecoder {
    /// Enough for the EXIF block of essentially every camera JPEG: measured across phone and
    /// compact-camera libraries, a 64 KiB header window yielded an embedded thumbnail for
    /// every single file. Larger budgets only transfer more bytes.
    public static let defaultReadBudget = 128 * 1024
    /// Network volumes pay per byte, so they start smaller; the decoder escalates when needed.
    public static let networkReadBudget = 64 * 1024
    /// Formats that keep their index at the *end* of the file, so a header read cannot answer
    /// anything at all: asking an AVIF for a 768-pixel frame out of its first 256 KiB returns
    /// `nil` every time, and only a whole-file read produces pixels. They are also the formats
    /// that are small in practice (an AVIF of a 24-megapixel photo is a few hundred kilobytes),
    /// so for these — and only these — it is worth one bigger read to answer in a single pass.
    public static let indexAtEndExtensions: Set<String> = ["avif", "heic", "heif", "avifs"]
    /// Raw formats keep their usable JPEG preview well inside the file — on a Leica DNG the first
    /// is at 96 KB and the second at 217 KB — but never in the first 128 KB, so they get the same
    /// bigger budget as the formats whose index sits at the end. Reading 4 MB to answer a raw file
    /// is still an order of magnitude better than decoding its 32 MB sensor frame.
    public static let rawExtensions: Set<String> = ["dng", "cr2", "cr3", "nef", "arw", "raf", "rw2", "orf", "pef", "srw", "srw2"]
    /// Read budget for those formats. Sized so that a whole AVIF, which is what makes the read
    /// useful, usually fits: measured on a Lightroom-exported library, 287 KB to 7 MB.
    public static let wholeFileBudget = 4 * 1024 * 1024
    /// Limit compressed input per worker independently of the decoded-image cache.
    /// Larger files remain readable through a file-backed ImageIO source.
    static let maximumBufferedSourceBytes = 32 * 1024 * 1024

    /// The budget this file deserves: JPEGs are answered from a small header, AVIF and HEIC are
    /// not answered from a header at all.
    @inline(__always)
    static func effectiveBudget(for url: URL, requested: Int) -> Int {
        let budget = min(maximumBufferedSourceBytes, max(64 * 1024, requested))
        let ext = url.pathExtension.lowercased()
        guard indexAtEndExtensions.contains(ext) || rawExtensions.contains(ext) else { return budget }
        return max(budget, wholeFileBudget)
    }

    /// Decodes a file to at most `maxPixelSize` on its longest edge.
    ///
    /// Reads once in the common case. This used to read the header, decide the embedded thumbnail
    /// was too small, read a bigger window, decide again, and then read the whole file — three
    /// passes over a 13 MB camera JPEG, measured at 23 MB of traffic for a single thumbnail. The
    /// normal path reuses the first read and appends missing bytes in place. Very large
    /// sources use ImageIO's file access instead of accumulating the entire payload.
    ///
    /// - Parameter satisfies: the edge the caller is going to draw at. The file's own thumbnail is
    ///   only accepted when it reaches this, because a 160×120 thumbnail in a 480-pixel tile is a
    ///   three-fold enlargement, while the same thumbnail in a 96-pixel list row is the answer.
    /// Decodes a file to at most `maxPixelSize` on its longest edge.
    ///
    /// Supports 256 KiB chunked cancellable reads (`shouldContinue`), reuses the already-read header
    /// bytes instead of opening the file twice, extracts `sourceDimensions` directly in memory, and
    /// answers RAW files from their verified TIFF/RAF/CR3 container orientation + embedded JPEG preview
    /// (~512 KiB instead of 30–50 MiB full sensor demosaicing).
    public static func decode(url: URL, maxPixelSize: Int,
                              readBudget: Int = defaultReadBudget,
                              satisfies drawnEdge: Int = 0,
                              knownFileSize: Int64? = nil,
                              network: Bool = false,
                              shouldContinue: @escaping () -> Bool = { true }) throws -> ThumbnailResult {
        guard url.isFileURL else { throw CocoaError(.fileReadInvalidFileName) }
        return try autoreleasepool {
            guard shouldContinue() else { throw CancellationError() }
            let edge = min(MediaLimits.previewSide, max(1, maxPixelSize))
            let floor = drawnEdge > 0 ? drawnEdge : edge
            let ext = url.pathExtension.lowercased()

            // RAW fast path: read only the 512 KiB header (+ 64 KiB IFD0 window if IFD0 sits at EOF)
            // plus the embedded JPEG preview slice, rotated by the verified container orientation.
            if rawExtensions.contains(ext) {
                if let fastRaw = try RawPreviewExtractor.extract(
                    url: url, maxPixelSize: edge,
                    minimumEdge: min(floor, 480), network: network,
                    shouldContinue: shouldContinue
                ) {
                    return fastRaw
                }
                guard shouldContinue() else { throw CancellationError() }
                return try fileBacked(url: url, edge: edge, network: network, shouldContinue: shouldContinue)
            }

            if ext == "tiff" || ext == "tif" {
                return try fileBacked(url: url, edge: edge, network: network, shouldContinue: shouldContinue)
            }

            let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            defer { close(fd) }

            // A hint may refer to the previous file in this directory slot.
            var statBuf = stat()
            guard fstat(fd, &statBuf) == 0, statBuf.st_mode & S_IFMT == S_IFREG, statBuf.st_size > 0 else {
                throw CocoaError(.fileReadUnknown)
            }
            guard statBuf.st_size <= MediaLimits.photoBytes else { throw MediaLimits.Limit.photo }
            let fileSize = Int(statBuf.st_size)
            if network { _ = fcntl(fd, F_RDAHEAD, 0) }
            let budget = ThumbnailDecoder.effectiveBudget(for: url, requested: readBudget)
            let initialLimit = min(budget, fileSize)
            var data = try readChunked(fd: fd, offset: 0, limit: max(1, initialLimit), shouldContinue: shouldContinue)
            guard !data.isEmpty else {
                throw failure(L("无法读取图片（文件可能已移动或网络已断开）"))
            }

            let heavy = try needsIsolation(header: data)
            if data.count >= fileSize {
                return try finished(data, url: url, edge: edge, network: network, needed: shouldContinue)
            }
            if let embedded = embeddedResult(in: data, edge: edge, usableAs: floor) { return embedded }
            guard shouldContinue() else { throw CancellationError() }
            if fileSize > maximumBufferedSourceBytes || heavy {
                return try fileBacked(url: url, edge: edge, network: network, inspectedBytes: data.count,
                                      shouldContinue: shouldContinue)
            }

            // Camera APP segments can hide the SOF beyond the 64 KiB SMB prefix.
            // Reuse the first ordinary tail chunk before buffering the entire
            // image. A metadata seek per segment would penalize normal photos.
            let chunk = 256 * 1024
            if network, ImageDecodeWorker.isAvailable, fileSize - data.count > chunk,
               isJPEG(data), RawPreviewExtractor.baselineJPEGDimensions(in: data) == nil {
                let start = data.count
                try appendChunks(to: &data, fd: fd, offset: start, limit: chunk, chunkSize: chunk,
                                 shouldContinue: shouldContinue)
                if try needsIsolation(header: data) {
                    return try fileBacked(url: url, edge: edge, network: true, inspectedBytes: data.count,
                                          shouldContinue: shouldContinue)
                }
            }

            // Continue on the same descriptor without holding a second copy of the tail.
            let offset = data.count
            data.reserveCapacity(fileSize)
            try appendChunks(to: &data, fd: fd, offset: offset, limit: fileSize - offset,
                             chunkSize: chunk, shouldContinue: shouldContinue)
            guard shouldContinue() else { throw CancellationError() }
            return try finished(data, url: url, edge: edge, network: network, needed: shouldContinue)
        }
    }

    /// Check demand between chunks. The duration of an outstanding read
    /// depends on the volume and network, even for a small request.
    static func readChunked(fd: Int32, offset: Int, limit: Int,
                            chunkSize: Int = 256 * 1024,
                            shouldContinue: () -> Bool) throws -> Data {
        guard limit > 0 else { return Data() }
        var data = Data()
        data.reserveCapacity(min(limit, 1024 * 1024))
        try appendChunks(to: &data, fd: fd, offset: offset, limit: limit,
                         chunkSize: chunkSize, shouldContinue: shouldContinue)
        return data
    }

    private static func appendChunks(to data: inout Data, fd: Int32, offset: Int, limit: Int,
                                     chunkSize: Int, shouldContinue: () -> Bool) throws {
        var temp = [UInt8](repeating: 0, count: min(chunkSize, limit))
        var cursor = offset
        var remaining = limit
        while remaining > 0 {
            guard shouldContinue() else { throw CancellationError() }
            let ask = min(temp.count, remaining)
            let got = temp.withUnsafeMutableBytes { raw -> Int in
                pread(fd, raw.baseAddress, ask, off_t(cursor))
            }
            if got < 0 && errno == EINTR { continue }
            // A disconnected SMB handle may open successfully yet fail its first
            // pread. A partial buffer in that case is not a corrupt photograph.
            if got < 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            if got == 0 { break }
            data.append(temp, count: got)
            cursor += got
            remaining -= got
            if got < ask { break }
        }
    }

    /// Decide from the SOF or IHDR when possible. Asking ImageIO for properties
    /// on a direct provider can cause a full read before any pixels are decoded.
    static func needsIsolation(header: Data) throws -> Bool {
        let size: (width: Int, height: Int)?
        if header.count >= 24, header.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
           header.dropFirst(12).starts(with: [73, 72, 68, 82]) {
            size = header.withUnsafeBytes { raw in
                (Int(UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: 16, as: UInt32.self))),
                 Int(UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: 20, as: UInt32.self))))
            }
        } else {
            size = RawPreviewExtractor.baselineJPEGDimensions(in: header)
        }
        guard let size else { return false }
        guard MediaLimits.accepts(width: size.width, height: size.height) else { throw MediaLimits.Limit.photo }
        return ImageDecodeWorker.isAvailable && size.width * size.height > ImageDecodeWorker.isolationPixels
    }

    /// A small compressed file may still describe hundreds of megapixels.
    /// Inspect the header before allocating or entering the native decoder.
    private static func finished(_ data: Data, url: URL, edge: Int, network: Bool,
                                 needed: @escaping () -> Bool) throws -> ThumbnailResult {
        guard let source = imageSource(data), let props = properties(of: source) else {
            throw failure(L("无法完整解码 %@", url.lastPathComponent))
        }
        let type = CGImageSourceGetType(source) as String?
        _ = try MediaLimits.primarySize(props, type: type)
        if ImageDecodeWorker.isAvailable && ImageDecodeWorker.needsIsolation(props, type: type) {
            return try fileBacked(url: url, edge: edge, network: network, inspectedBytes: data.count, shouldContinue: needed)
        }
        guard needed() else { throw CancellationError() }
        guard let result = downscaleComplete(source, edge: edge, jpeg: isJPEG(data), bytesRead: data.count,
                                             properties: props) else {
            throw failure(L("无法完整解码 %@", url.lastPathComponent))
        }
        return result
    }

    private static func fileBacked(url: URL, edge: Int, network: Bool, inspectedBytes: Int = 0,
                                   shouldContinue: @escaping () -> Bool) throws -> ThumbnailResult {
        let (result, bytes) = try PreviewDecoder.readPrimary(url: url, edge: edge, network: network,
            thumbnail: true, alreadyInspected: inspectedBytes > 0, shouldContinue: shouldContinue)
        let dimensions = result.sourcePixelSize.map { (Int($0.width), Int($0.height)) }
        return ThumbnailResult(image: result.image, source: .full, bytesRead: inspectedBytes + bytes,
                               sourceDimensions: dimensions, metadata: result.metadata)
    }

    /// The camera's own embedded thumbnail, for a wall that wants to show *something* at once.
    ///
    /// Returns `nil` when the file has no thumbnail worth showing — a 40-megapixel camera JPEG
    /// usually embeds a 160×120 one, which is a fifth of what a tile needs. `nil` means "read the
    /// file": there is no cheap middle ground. A partly-decoded frame of a JPEG is not a blurry
    /// photo, it is a photo with the unread part painted black — measured on 13 MB camera files,
    /// reading 12 of 13 MB still left 13–20% of the frame black — so the decoder never returns
    /// one.
    ///
    /// The shortcut is only taken when it is at most a third of an enlargement. A camera's
    /// 160×120 thumbnail filling a 480-pixel tile is the blur this whole path exists to avoid, but
    /// the same thumbnail in a 128-pixel tile is nearly the right size — so the decision is made
    /// per request, not per file.
    ///
    /// - Parameter covering: how much of the requested edge the thumbnail has to cover to be worth
    ///   showing. `1` would mean "only accept a thumbnail as big as the request", which no camera
    ///   file has; `3` accepts one a third of the size.
    public static func decodeQuickly(url: URL, maxPixelSize: Int,
                                     readBudget: Int = defaultReadBudget,
                                     minimumEdge: Int = 0,
                                     covering: Int = 3,
                                     knownFileSize: Int64? = nil,
                                     network: Bool = false,
                                     maximumRawBytes: Int = 42 * 1024 * 1024,
                                     shouldContinue: () -> Bool = { true }) throws -> ThumbnailResult? {
        guard url.isFileURL else { return nil }
        guard shouldContinue() else { throw CancellationError() }
        let edge = min(MediaLimits.previewSide, max(1, maxPixelSize))
        let ext = url.pathExtension.lowercased()
        if rawExtensions.contains(ext) {
            return try RawPreviewExtractor.extract(url: url, maxPixelSize: edge,
                                                   minimumEdge: max(96, minimumEdge), network: network,
                                                   maximumBytes: maximumRawBytes, shouldContinue: shouldContinue)
        }
        let budget = min(maximumBufferedSourceBytes, max(64 * 1024, readBudget))
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var statBuf = stat()
        guard fstat(fd, &statBuf) == 0, statBuf.st_mode & S_IFMT == S_IFREG, statBuf.st_size > 0 else { return nil }
        guard statBuf.st_size <= MediaLimits.photoBytes else { throw MediaLimits.Limit.photo }
        if network { _ = fcntl(fd, F_RDAHEAD, 0) }
        let knownSize = Int(statBuf.st_size)
        let limit = min(budget, knownSize)
        let head = try readChunked(fd: fd, offset: 0, limit: max(1, limit), shouldContinue: shouldContinue)
        guard !head.isEmpty else { return nil }
        if head.count >= knownSize { return downscaleComplete(head, edge: edge) }
        let floor = minimumEdge > 0 ? minimumEdge : max(96, edge / max(1, covering))
        return quickEmbedded(in: head, edge: edge, floor: floor)
    }

    static func quickEmbedded(in head: Data, edge: Int, floor: Int) -> ThumbnailResult? {
        guard let embedded = embeddedResult(in: head, edge: edge, usableAs: 0) else { return nil }
        guard min(embedded.image.width, embedded.image.height) >= floor, isUsable(embedded.image) else { return nil }
        return embedded
    }

    /// Finds a JPEG preview sitting inside a raw file and decodes it from the bytes at hand.
    ///
    /// RAW formats store one or more ready-made JPEGs for exactly this purpose — a camera's own
    /// playback image — but they are private sub-images: `CGImageSourceGetCount` reports one image
    /// and it is the sensor frame, so the fast path has to find the previews itself. Every preview
    /// that starts inside `data` is decoded and the biggest one wins, because the first is usually
    /// a 160×120 postage stamp and the useful one is further in.
    ///
    /// - Parameter minimumEdge: the shortest side worth returning; a preview below it is not an
    ///   answer. Zero means any size will do, which is what a caller with no view of its own wants.
    public static func embeddedPreview(in data: Data, edge: Int, minimumEdge: Int) -> ThumbnailResult? {
        var best: (image: CGImage, bytes: Int)?
        let bytes = [UInt8](data)
        var start = 0
        while start + 3 < bytes.count {
            guard bytes[start] == 0xFF, bytes[start + 1] == 0xD8, bytes[start + 2] == 0xFF else {
                start += 1
                continue
            }
            guard let end = scanJPEG(bytes, from: start) else { break }
            if let image = decodeJPEG(Array(bytes[start..<min(end, bytes.count)]), edge: edge),
               min(image.width, image.height) >= minimumEdge,
               !isPartlyBlack(image),
               image.width * image.height > (best?.image.width ?? 0) * (best?.image.height ?? 0) {
                best = (image, start)
            }
            start = max(end, start + 3)
        }
        guard let best else { return nil }
        return ThumbnailResult(image: best.image, source: .embedded, bytesRead: data.count)
    }

    /// Walks JPEG segments from `start` to find where the image ends, or `nil` when the buffer
    /// stops first. Segment lengths are what make this exact: the entropy-coded scan that follows
    /// `FFDA` has no length, so it is skipped by looking for the next real marker, which is how the
    /// end of a preview is told apart from a coincidental `FFD9` inside its own compressed data.
    private static func scanJPEG(_ bytes: [UInt8], from start: Int) -> Int? {
        var position = start + 2
        while position + 4 <= bytes.count {
            guard bytes[position] == 0xFF else { return nil }
            let marker = bytes[position + 1]
            if marker == 0xD9 { return position + 2 }
            if marker == 0xDA {
                position += 2
                while position + 1 < bytes.count {
                    if bytes[position] == 0xFF, bytes[position + 1] != 0x00, bytes[position + 1] != 0xFF,
                       !(0xD0...0xD7).contains(bytes[position + 1]) {
                        break
                    }
                    position += 1
                }
                continue
            }
            if marker == 0xD8 || (0xD0...0xD7).contains(marker) {
                position += 2
                continue
            }
            let length = Int(bytes[position + 2]) << 8 | Int(bytes[position + 3])
            guard length >= 2 else { return nil }
            position += 2 + length
        }
        return nil
    }

    /// Decodes a JPEG handed over as raw bytes. ImageIO answers with the highest-resolution frame
    /// the bytes can produce, so a preview whose tail has not been read yet still yields a picture
    /// when enough of it arrived.
    private static func decodeJPEG(_ bytes: [UInt8], edge: Int) -> CGImage? {
        guard bytes.count > 128 else { return nil }
        let source = CGImageSourceCreateIncremental([kCGImageSourceShouldCache: false] as CFDictionary)
        CGImageSourceUpdateData(source, Data(bytes) as CFData, false)
        guard CGImageSourceGetCount(source) > 0 else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, edge),
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }

    /// The file's own thumbnail, if it declares one. For JPEG, only pass complete metadata
    /// segments to ImageIO. On a partial primary JPEG scan it can return an incomplete main
    /// image even when thumbnail synthesis is disabled.
    ///
    /// - Parameters:
    ///   - usableAs: reject a thumbnail that cannot fill this edge. A camera's embedded thumbnail
    ///     is often 160×120, and accepting one for a tile that needs 480 pixels is what "模糊"
    ///     looks like: the photo is then drawn as a 3× enlargement of it. Since the source here is
    ///     header-only and therefore "complete", this is an exact measurement of the thumbnail the
    ///     file really carries, not of what ImageIO could have synthesized from the image.
    public static func embeddedThumbnail(in data: Data, edge: Int, usableAs required: Int = 0) -> CGImage? {
        embeddedResult(in: data, edge: edge, usableAs: required)?.image
    }

    private static func embeddedResult(in data: Data, edge: Int, usableAs required: Int) -> ThumbnailResult? {
        guard !data.isEmpty else { return nil }
        let isJPEGBuffer = isJPEG(data)
        if data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) { return nil }
        let bytes = isJPEGBuffer ? data.prefix(jpegHeaderLength(data)) : data
        let source = CGImageSourceCreateIncremental([kCGImageSourceShouldCache: false] as CFDictionary)
        CGImageSourceUpdateData(source, bytes as CFData, false)
        let indexed = CGImageSourceGetCount(source) > 0
        let props = indexed ? CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] : nil
        if let props, props[kCGImagePropertyPixelWidth] != nil, props[kCGImagePropertyPixelHeight] != nil,
           MediaLimits.dimensions(props) == nil { return nil }
        let embedded = indexed ? CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: min(MediaLimits.previewSide, max(1, edge)),
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary) : nil
        // Some complete APP1 segments are ignored by incremental ImageIO until
        // it sees scan data. Never hand it a partial primary JPEG as a workaround.
        let imageIOHadOrientation = embedded != nil && (props?[kCGImagePropertyOrientation] as? NSNumber) != nil
        let fallback = isJPEGBuffer && !imageIOHadOrientation ? jpegExif(in: bytes) : nil
        guard var image = embedded ?? fallback?.jpegThumbnail.flatMap({ downscaleComplete($0, edge: edge)?.image })
        else { return nil }

        // 1. 裁掉相机 DCF 规范在 4:3 (160×120) 内嵌缩略图上下（或预旋转后左右）填充的对称纯黑边，还原真实 3:2 / 16:9 画幅。
        image = trimDCFBlackBars(image)

        // 2. 真实相机 JPEG（如索尼/理光）的 APP1+APP2 头部常超过 64 KiB，`jpegMetadata` 在 SOF0 之前截断时
        //    ImageIO 读不出主图 IFD0 的 Orientation（返回 nil），导致竖拍内嵌缩略图横躺。此时直接从 APP1 TIFF IFD0 补齐方向。
        if let exifOrientation = fallback?.tags[0x0112]?.first.map(Int.init),
           (2...8).contains(exifOrientation) {
            let needsAxisSwap = (5...8).contains(exifOrientation)
            if !needsAxisSwap || image.width >= image.height,
               let rotated = RawPreviewExtractor.orient(image, exifOrientation: exifOrientation) {
                image = rotated
            }
        }

        guard required <= 0 || min(image.width, image.height) >= Int(Double(required) * 0.9) else { return nil }
        let summary = PhotoMetadata(properties: props ?? [:])
        let shape = isJPEGBuffer ? jpegDimensions(data, properties: props, exif: fallback) : nil
        return ThumbnailResult(image: image, source: .embedded, bytesRead: data.count,
                               sourceDimensions: shape ?? props.flatMap(dimensions),
                               metadata: fallback?.metadata.merging(summary) ?? summary)
    }

    private static func jpegDimensions(_ data: Data, properties: [CFString: Any]?,
                                       exif: RawPreviewExtractor.IFDRecord?) -> (width: Int, height: Int)? {
        guard let (w, h) = RawPreviewExtractor.baselineJPEGDimensions(in: data),
              MediaLimits.accepts(width: w, height: h) else { return nil }
        let orientation = exif?.tags[0x0112]?.first.map(Int.init)
            ?? (properties?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        return (5...8).contains(orientation) ? (h, w) : (w, h)
    }

    /// 从 JPEG 头部的 `APP1 (Exif\0\0)` 段直接解析 TIFF `IFD0` 的 `Orientation (0x0112)` 标签。
    private static func jpegExif(in data: Data) -> RawPreviewExtractor.IFDRecord? {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> RawPreviewExtractor.IFDRecord? in
            guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            let count = raw.count
            guard count > 16, bytes[0] == 0xFF, bytes[1] == 0xD8 else { return nil }
            var offset = 2
            while offset + 4 <= count, bytes[offset] == 0xFF {
                while offset < count, bytes[offset] == 0xFF { offset += 1 }
                if offset >= count { break }
                let marker = bytes[offset]
                offset += 1
                if marker == 0xDA || marker == 0xD9 { break }
                if marker == 0x01 || marker == 0xD8 || (0xD0...0xD7).contains(marker) { continue }
                guard offset + 2 <= count else { break }
                let segLen = (Int(bytes[offset]) << 8) | Int(bytes[offset + 1])
                guard segLen >= 2, offset + segLen <= count else { break }
                let payloadStart = offset + 2
                let payloadLen = segLen - 2
                if marker == 0xE1, payloadLen >= 14,
                   bytes[payloadStart] == 0x45,     // 'E'
                   bytes[payloadStart + 1] == 0x78, // 'x'
                   bytes[payloadStart + 2] == 0x69, // 'i'
                   bytes[payloadStart + 3] == 0x66, // 'f'
                   bytes[payloadStart + 4] == 0x00,
                   bytes[payloadStart + 5] == 0x00 {
                    let tiffStart = data.startIndex + payloadStart + 6
                    let tiffEnd = data.startIndex + payloadStart + payloadLen
                    let tiffSlice = data.subdata(in: tiffStart..<tiffEnd)
                    if let ifd0 = RawPreviewExtractor.parseStandaloneTIFF(tiffSlice, requireAuthenticRoot: false,
                                                                         includeExif: true) {
                        return ifd0
                    }
                }
                offset += segLen
            }
            return nil
        }
    }

    /// 自动裁切相机在 160×120 / 320×240 等小尺寸 EXIF 缩略图上下或左右填充的对称纯黑信箱黑边。
    private static func trimDCFBlackBars(_ image: CGImage) -> CGImage {
        let w = image.width, h = image.height
        guard w >= 64, h >= 48, max(w, h) <= 640 else { return image }
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let rendered = rgba.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress, width: w, height: h,
                bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard rendered else { return image }

        func isBlackRow(_ y: Int) -> Bool {
            var brightPixels = 0
            var lumaSum = 0
            let rowBase = y * w * 4
            for x in 0..<w {
                let i = rowBase + x * 4
                let m = max(rgba[i], max(rgba[i + 1], rgba[i + 2]))
                lumaSum += Int(m)
                if m > 16 { brightPixels += 1 }
            }
            return brightPixels * 33 <= w && (lumaSum / w) <= 5
        }

        func rowHasContent(_ y: Int) -> Bool {
            guard y >= 0, y < h else { return false }
            var maxVal = 0
            var sum = 0
            let rowBase = y * w * 4
            for x in 0..<w {
                let i = rowBase + x * 4
                let m = Int(max(rgba[i], max(rgba[i + 1], rgba[i + 2])))
                sum += m
                if m > maxVal { maxVal = m }
            }
            return (sum / w) >= 8 || maxVal >= 26
        }

        let maxRowBar = h / 4
        var topBar = 0
        while topBar < maxRowBar && isBlackRow(topBar) { topBar += 1 }
        var bottomBar = 0
        while bottomBar < maxRowBar && isBlackRow(h - 1 - bottomBar) { bottomBar += 1 }

        if topBar >= 3, bottomBar >= 3, abs(topBar - bottomBar) <= 2,
           rowHasContent(topBar) || rowHasContent(h - 1 - bottomBar) {
            let bar = min(topBar, bottomBar)
            if h - bar * 2 >= 48,
               let cropped = image.cropping(to: CGRect(x: 0, y: bar, width: w, height: h - bar * 2)) {
                return cropped
            }
        }

        func isBlackCol(_ x: Int) -> Bool {
            var brightPixels = 0
            var lumaSum = 0
            for y in 0..<h {
                let i = (y * w + x) * 4
                let m = max(rgba[i], max(rgba[i + 1], rgba[i + 2]))
                lumaSum += Int(m)
                if m > 16 { brightPixels += 1 }
            }
            return brightPixels * 33 <= h && (lumaSum / h) <= 5
        }

        func colHasContent(_ x: Int) -> Bool {
            guard x >= 0, x < w else { return false }
            var maxVal = 0
            var sum = 0
            for y in 0..<h {
                let i = (y * w + x) * 4
                let m = Int(max(rgba[i], max(rgba[i + 1], rgba[i + 2])))
                sum += m
                if m > maxVal { maxVal = m }
            }
            return (sum / h) >= 8 || maxVal >= 26
        }

        let maxColBar = w / 4
        var leftBar = 0
        while leftBar < maxColBar && isBlackCol(leftBar) { leftBar += 1 }
        var rightBar = 0
        while rightBar < maxColBar && isBlackCol(w - 1 - rightBar) { rightBar += 1 }

        if leftBar >= 3, rightBar >= 3, abs(leftBar - rightBar) <= 2,
           colHasContent(leftBar) || colHasContent(w - 1 - rightBar) {
            let bar = min(leftBar, rightBar)
            if w - bar * 2 >= 48,
               let cropped = image.cropping(to: CGRect(x: bar, y: 0, width: w - bar * 2, height: h)) {
                return cropped
            }
        }

        return image
    }

    static func isJPEG(_ data: Data) -> Bool {
        data.starts(with: [0xFF, 0xD8, 0xFF])
    }

    static func jpegHeaderLength(_ data: Data) -> Int {
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Int in
            var offset = 2
            while offset + 3 < bytes.count, bytes[offset] == 0xFF {
                let marker = bytes[offset + 1]
                if marker == 0xFF {
                    offset += 1
                    continue
                }
                // Everything after the first SOS (or EOI) belongs to the main image.
                if marker == 0xDA || marker == 0xD9 { break }
                if marker == 0x01 || (0xD0...0xD7).contains(marker) {
                    offset += 2
                    continue
                }
                let length = Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
                guard length >= 2, offset + 2 + length <= bytes.count else { break }
                offset += 2 + length
            }
            return offset
        }
    }

    /// The file's real pixel dimensions, read from its metadata without decoding it.
    ///
    /// This is what decides the shape of a tile: a camera's embedded thumbnail is often 4:3 while
    /// the photo is 3:2, so measuring a tile by its thumbnail would lay the wall out for the wrong
    /// shape and move everything below it when the real image arrived.
    ///
    /// Read the header first. Even asking ImageIO only for properties on a
    /// direct provider may cause it to read the entire payload.
    public static func pixelDimensions(of url: URL) -> (width: Int, height: Int)? {
        imageInfo(for: url).dimensions
    }

    /// Explicit metadata inspection may need the index at the end of a HEIC.
    /// Do not mark an unreadable file as inspected with empty fields.
    public static func metadataForInspection(of url: URL, shouldContinue: @escaping () -> Bool) -> PhotoMetadata? {
        imageInfo(for: url, byteLimit: maximumBufferedSourceBytes, shouldContinue: shouldContinue)
            .metadata?.merging(PhotoMetadata(inspected: true))
    }

    static func imageInfo(for url: URL, byteLimit: Int = 2 * 1024 * 1024,
                          shouldContinue: @escaping () -> Bool = { true })
        -> (dimensions: (width: Int, height: Int)?, metadata: PhotoMetadata?) {
        guard let file = try? PreviewFile(url: url, byteLimit: byteLimit, needed: shouldContinue) else { return (nil, nil) }
        _ = fcntl(file.fd, F_RDAHEAD, 0)
        return autoreleasepool {
            do {
                let head = try file.readPrefix(upTo: min(byteLimit, 256 * 1024))
                let options = [kCGImageSourceShouldCache: false] as CFDictionary
                let full = head.count == file.length
                let source = CGImageSourceCreateIncremental(options)
                CGImageSourceUpdateData(source, head as CFData, full)
                let fields = properties(of: source)
                let partial = PhotoMetadata(properties: fields ?? [:])
                try file.check()
                if isJPEG(head) {
                    let exif = jpegExif(in: head)
                    if let size = jpegDimensions(head, properties: fields, exif: exif) {
                        return (size, exif?.metadata.merging(partial) ?? partial)
                    }
                } else if let index = try RawPreviewExtractor.directoryInfo(head: head, file: file) {
                    try file.check()
                    return (index.size, index.metadata.merging(partial))
                }
                if let fields, let size = dimensions(fields) {
                    if let png = try pngMetadata(head, file: file) { return (size, png.merging(partial)) }
                    if full { return (size, partial) }
                }
                if !full, file.length <= byteLimit {
                    // The provider reuses the prefix. Check for a cancelled or
                    // failed read even when ImageIO returns partial properties.
                    if let complete = CGImageSourceCreateWithDataProvider(try file.provider(), options),
                       let props = properties(of: complete), let size = dimensions(props) {
                        try file.check()
                        return (size, PhotoMetadata(properties: props))
                    }
                    try file.check()
                }
                // An incomplete header may establish the aspect ratio but
                // cannot prove that the rest of the file has no metadata.
                return (fields.flatMap(dimensions), partial == PhotoMetadata() ? nil : partial)
            } catch {
                return (nil, nil)
            }
        }
    }

    /// Skip PNG pixels by length. ImageIO can miss eXIf following IDAT, even
    /// with the complete file. Accept a single bounded, CRC-checked TIFF there.
    private static func pngMetadata(_ head: Data, file: PreviewFile) throws -> PhotoMetadata? {
        guard head.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else { return nil }
        var cursor = 8
        var passedPixels = false
        var probes = 0
        var exif: PhotoMetadata?
        for _ in 0..<256 {
            guard cursor <= file.length - 12 else { return nil }
            if cursor + 12 > head.count {
                guard passedPixels, probes < 12 else { return nil }
                probes += 1
            }
            let chunk = try file.bytes(at: cursor, count: 12)
            if chunk.elementsEqual(MediaLimits.pngEnd) {
                guard passedPixels, cursor + 12 == file.length else { return nil }
                return exif ?? PhotoMetadata()
            }
            let length = chunk.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))) }
            guard length <= file.length - cursor - 12 else { return nil }
            if chunk[4..<8].elementsEqual("IDAT".utf8) { passedPixels = true }
            else if chunk[4..<8].elementsEqual("eXIf".utf8) {
                guard exif == nil, (16...1_048_576).contains(length) else { return nil }
                let bytes = try file.bytes(at: cursor + 4, count: length + 8)
                let valid = bytes.withUnsafeBytes { raw in
                    crc32(0, raw.bindMemory(to: UInt8.self).baseAddress, UInt32(length + 4)) ==
                        UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: length + 4, as: UInt32.self))
                }
                guard valid, let record = RawPreviewExtractor.parseStandaloneTIFF(
                    bytes[4..<(4+length)], requireAuthenticRoot: false, includeExif: true) else { return nil }
                exif = record.metadata
            } else if passedPixels { return nil }
            cursor += length + 12
        }
        return nil
    }

    private static func properties(of source: CGImageSource) -> [CFString: Any]? {
        guard CGImageSourceGetCount(source) > 0 else { return nil }
        return CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    }

    public static func dimensions(_ properties: [CFString: Any]) -> (width: Int, height: Int)? {
        guard let (width, height) = MediaLimits.dimensions(properties) else { return nil }
        // An EXIF orientation of 5–8 swaps the axes.
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        return (5...8).contains(orientation) ? (height, width) : (width, height)
    }

    private static func imageSource(_ data: Data) -> CGImageSource? {
        guard ImageIntegrity.complete(data) else { return nil }
        return CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
    }

    private static func downscaleComplete(_ data: Data, edge: Int) -> ThumbnailResult? {
        guard let source = imageSource(data), let props = properties(of: source),
              !ImageDecodeWorker.needsIsolation(props, type: CGImageSourceGetType(source) as String?) else { return nil }
        return downscaleComplete(source, edge: edge, jpeg: isJPEG(data), bytesRead: data.count, properties: props)
    }

    private static func downscaleComplete(_ source: CGImageSource, edge: Int, jpeg: Bool, bytesRead: Int,
                                          properties props: [CFString: Any]) -> ThumbnailResult? {
        guard !jpeg || CGImageSourceGetStatus(source) == .statusComplete,
              let size = try? MediaLimits.primarySize(props, type: CGImageSourceGetType(source) as String?) else { return nil }
        let maximum = PreviewDecoder.maximumEdge(for: CGSize(width: size.width, height: size.height))
        guard let decoded = downscale(source: source, edge: min(maximum, max(1, edge))),
              MediaLimits.accepts(width: decoded.width, height: decoded.height, pixels: MediaLimits.previewPixels)
        else { return nil }
        return ThumbnailResult(image: decoded, source: .full, bytesRead: bytesRead,
                               sourceDimensions: dimensions(props), metadata: PhotoMetadata(properties: props))
    }

    /// Rejects a thumbnail whose pixels are mostly missing.
    ///
    /// A JPEG cut mid-scan gives ImageIO a partially decodable image: what arrived is exact,
    /// what did not is filled black, and the missing regions are whole MCU bands rather than a
    /// scatter of pixels. Measured on a truncated file, sampled dark cells ran 62–75%; the
    /// same measurement on a complete decode of a dark photo stayed at or below 25%. An 8×8
    /// grid with a 50% threshold therefore sits between the two with room to spare, so a
    /// genuine photo is never discarded while a truncated one always is.
    public static func isUsable(_ image: CGImage) -> Bool {
        let grid = 8
        var bitmap = [UInt8](repeating: 0, count: grid * grid * 4)
        let drawn: Bool = bitmap.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: grid, height: grid,
                bitsPerComponent: 8, bytesPerRow: grid * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: grid, height: grid))
            return true
        }
        guard drawn else { return true }
        var dark = 0
        for index in stride(from: 0, to: bitmap.count, by: 4)
        where bitmap[index] < 10 && bitmap[index + 1] < 10 && bitmap[index + 2] < 10 {
            dark += 1
        }
        return dark * 2 <= grid * grid
    }

    /// Rejects a frame with a large blank region, which is what a partly-read JPEG decodes to.
    ///
    /// `isUsable` allows a dark photo (dark pixels are legitimate); this is stricter, because the
    /// only frames it judges are ones produced from an incomplete buffer, where a black band means
    /// missing data rather than a dark scene. Measured on a 13 MB camera JPEG read to 32%, the
    /// frame came out 35–50% black and a small camera thumbnail out of the same truncated buffer
    /// 58%, while complete decodes of those files stay under 5%. The threshold sits between the
    /// two with room for a genuinely dark night photo.
    public static func isPartlyBlack(_ image: CGImage, tolerance: Double = 0.25) -> Bool {
        let grid = 12
        var bitmap = [UInt8](repeating: 0, count: grid * grid * 4)
        let drawn: Bool = bitmap.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: grid, height: grid,
                bitsPerComponent: 8, bytesPerRow: grid * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: grid, height: grid))
            return true
        }
        guard drawn else { return false }
        var black = 0
        for index in stride(from: 0, to: bitmap.count, by: 4)
        where bitmap[index] < 8 && bitmap[index + 1] < 8 && bitmap[index + 2] < 8 {
            black += 1
        }
        return Double(black) / Double(grid * grid) > tolerance
    }

    /// Asks ImageIO to build a browse-sized image from the complete buffer.
    private static func downscale(source: CGImageSource, edge: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: edge,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }

    /// Reads at most `limit` bytes from the start of the file.
    public static func readHead(url: URL, limit: Int) -> Data? {
        guard url.isFileURL, limit > 0 else { return nil }
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return (try? handle.read(upToCount: limit)) ?? Data()
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "PhotoBrowser.Thumbnail", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

/// Extracts an oriented embedded JPEG preview from TIFF-based RAW containers (DNG, CR2, NEF, ARW,
/// RW2, ORF, PEF, SRW), Fujifilm RAF headers, and Canon CR3 ISO-BMFF (`ftypcrx `) containers using
/// targeted `pread` windows (~512 KiB instead of 30–60 MiB full sensor reads), strictly requiring a
/// verified container IFD structure.
enum RawPreviewExtractor {
    private static let initialWindowSize = 512 * 1024
    private static let ifdWindowSize = 64 * 1024
    private static let maxCR3MoovSize = 8 * 1024 * 1024
    private static let authenticRootTags: Set<UInt16> = [
        0x00FE, // NewSubfileType
        0x0100, // ImageWidth
        0x0101, // ImageLength
        0x010F, // Make
        0x0110, // Model
        0x0112, // Orientation
        0x014A, // SubIFDs
        0x8769, // ExifOffset
        0xC612  // DNGVersion
    ]
    /// Canon metadata UUID inside `moov` (`85c0b687-820f-11e0-8111-f4ce462b6a48`), carrying `CMT1` (IFD0), `CMT2` (ExifIFD), and `THMB`.
    private static let canonMoovUUID: [UInt8] = [
        0x85, 0xC0, 0xB6, 0x87, 0x82, 0x0F, 0x11, 0xE0,
        0x81, 0x11, 0xF4, 0xCE, 0x46, 0x2B, 0x6A, 0x48
    ]
    /// Canon top-level preview UUID (`eaf42b5e-1c98-4b88-b9fb-b7dc406e4d16`), carrying the `PRVW` JPEG box.
    private static let canonPreviewUUID: [UInt8] = [
        0xEA, 0xF4, 0x2B, 0x5E, 0x1C, 0x98, 0x4B, 0x88,
        0xB9, 0xFB, 0xB7, 0xDC, 0x40, 0x6E, 0x4D, 0x16
    ]

    struct JPEGSlice {
        let offset: Int
        let length: Int
        let width: Int
        let height: Int
        var isRenderedJXL = false
    }

    struct IFDRecord {
        var tags: [UInt16: [UInt32]] = [:]
        var nextIFD: Int = 0
        var authenticHits: Int = 0
        var metadata = PhotoMetadata()
        var jpegThumbnail: Data?
    }

    private struct BMFFBox {
        let offset: Int
        let size: Int
        let headerLength: Int
        let type: UInt32
        let uuid: [UInt8]?

        var payloadOffset: Int { offset + headerLength + (uuid != nil ? 16 : 0) }
        var endOffset: Int { offset + size }
        var payloadLength: Int { max(0, endOffset - payloadOffset) }
    }

    static func extract(url: URL, maxPixelSize: Int, minimumEdge: Int, network: Bool,
                        maximumBytes: Int = 42 * 1024 * 1024,
                        largeDetailOnly: Bool = false,
                        onTiledDNG: ((DNGDetail) -> Void)? = nil,
                        shouldContinue: () -> Bool) throws -> ThumbnailResult? {
        guard shouldContinue() else { throw CancellationError() }
        guard url.isFileURL else { throw CocoaError(.fileReadInvalidFileName) }
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }

        // The next RAW bytes are usually sensor data, not the next preview.
        // Suppress speculative reads on this descriptor only. Keep the file
        // cache and the scheduler's own prefetch of other photos intact.
        if network { _ = fcntl(fd, F_RDAHEAD, 0) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadUnknown) }
        guard st.st_size <= MediaLimits.photoBytes else { throw MediaLimits.Limit.photo }
        guard st.st_size > 64 else { return nil }
        return try extract(from: .file(fd), fileSize: Int(st.st_size), maxPixelSize: maxPixelSize,
                           minimumEdge: minimumEdge, maximumBytes: maximumBytes, largeDetailOnly: largeDetailOnly,
                           onTiledDNG: onTiledDNG, shouldContinue: shouldContinue)
    }

    /// RAF and CR3 and some TIFF/RAW variants have no compact SSH preview.
    /// Feed the same bounded parser with version-checked ranges in that case.
    static func extract(_ item: MediaItem, store: SSHLibraryStore, maxPixelSize: Int, minimumEdge: Int,
                        largeDetailOnly: Bool = false, onTiledDNG: ((DNGDetail) -> Void)? = nil,
                        shouldContinue: () -> Bool) throws -> ThumbnailResult? {
        guard item.kind == .raw, item.url.isSSHLibrary, item.size > 64,
              item.size <= MediaLimits.photoBytes else { return nil }
        return try extract(from: .library(item, store), fileSize: Int(item.size), maxPixelSize: maxPixelSize,
                           minimumEdge: minimumEdge, maximumBytes: 42 * 1024 * 1024, largeDetailOnly: largeDetailOnly,
                           onTiledDNG: onTiledDNG, shouldContinue: shouldContinue)
    }

    private enum ByteSource {
        case file(Int32)
        case library(MediaItem, SSHLibraryStore)

        func read(offset: Int, limit: Int, shouldContinue: () -> Bool) throws -> Data {
            switch self {
            case .file(let fd):
                return try ThumbnailDecoder.readChunked(fd: fd, offset: offset, limit: limit, shouldContinue: shouldContinue)
            case .library(let item, let store):
                guard offset >= 0, limit >= 0, limit <= item.size, offset <= Int(item.size) - limit else {
                    throw MediaLimits.Limit.readBudget
                }
                return try store.read(item, range: offset..<(offset + limit), needed: shouldContinue)
            }
        }
    }

    private static func extract(from source: ByteSource, fileSize: Int, maxPixelSize: Int, minimumEdge: Int,
                                maximumBytes: Int, largeDetailOnly: Bool, onTiledDNG: ((DNGDetail) -> Void)?,
                                shouldContinue: () -> Bool) throws -> ThumbnailResult? {
        var bytesRead = 0
        let headLimit = min(fileSize, initialWindowSize, max(0, maximumBytes))
        let head = try source.read(offset: 0, limit: headLimit, shouldContinue: shouldContinue)
        bytesRead += head.count
        guard head.count >= 16 else { return nil }

        if head.starts(with: "FUJIFILMCCD-RAW ".utf8) {
            if largeDetailOnly { return nil }
            return try extractRAF(source: source, head: head, fileSize: fileSize, maxPixelSize: maxPixelSize,
                                  minimumEdge: minimumEdge, initialBytesRead: bytesRead,
                                  maximumBytes: maximumBytes, shouldContinue: shouldContinue)
        }

        if isCR3Header(head) {
            if largeDetailOnly { return nil }
            return try extractCR3(source: source, head: head, fileSize: fileSize, maxPixelSize: maxPixelSize,
                                  minimumEdge: minimumEdge, initialBytesRead: bytesRead,
                                  maximumBytes: maximumBytes, shouldContinue: shouldContinue)
        }

        guard let (littleEndian, ifd0Offset) = tiffHeader(head, fileSize: fileSize) else { return nil }

        // Keep an optional tail window when tools like exiftool/Lightroom moved IFD0 near EOF.
        var tailWindowOffset = 0
        var tailWindow = Data()
        if ifd0Offset + 4096 > head.count {
            tailWindowOffset = ifd0Offset
            let len = min(ifdWindowSize, fileSize - tailWindowOffset, maximumBytes - bytesRead)
            tailWindow = try source.read(offset: tailWindowOffset, limit: len, shouldContinue: shouldContinue)
            bytesRead += tailWindow.count
        }

        func readBytes(offset: Int, length: Int) throws -> Data? {
            guard offset >= 0, length > 0, offset + length <= fileSize else { return nil }
            guard shouldContinue() else { throw CancellationError() }
            if offset + length <= head.count {
                return head.subdata(in: offset..<(offset + length))
            }
            if !tailWindow.isEmpty, offset >= tailWindowOffset,
               offset + length <= tailWindowOffset + tailWindow.count {
                let start = offset - tailWindowOffset
                return tailWindow.subdata(in: start..<(start + length))
            }
            guard offset + length - max(offset, head.count) <= maximumBytes - bytesRead else { return nil }
            if offset < head.count {
                var combined = head.subdata(in: offset..<head.count)
                let remLen = (offset + length) - head.count
                let rem = try source.read(offset: head.count, limit: remLen, shouldContinue: shouldContinue)
                bytesRead += rem.count
                guard rem.count == remLen else { return nil }
                combined.append(rem)
                return combined
            }
            // Some DNGs put IFD0 at the start but move the EXIF directory
            // to EOF. Reuse the tail window for its count, entries and strings.
            let remaining = fileSize - offset
            let keepTail = tailWindow.isEmpty && length <= 16 && remaining <= 4096
                && remaining <= maximumBytes - bytesRead
            let chunk = try source.read(offset: offset, limit: keepTail ? remaining : length, shouldContinue: shouldContinue)
            bytesRead += chunk.count
            guard chunk.count >= length else { return nil }
            if keepTail {
                tailWindowOffset = offset
                tailWindow = chunk
                return chunk.prefix(length)
            }
            return chunk
        }

        guard let index = try directory(at: ifd0Offset, littleEndian: littleEndian, fileSize: fileSize,
                                        readBytes: readBytes) else { return nil }
        let rootIFD = index.root, allIFDs = index.records, metadata = index.metadata
        let sensorWidth = index.width, sensorHeight = index.height, orientation = index.orientation
        let oversized = sensorWidth * sensorHeight > MediaLimits.automaticPixels
        if largeDetailOnly && (!oversized || rootIFD.tags[0xC612] == nil) { return nil }
        if oversized, orientation == 1, let onTiledDNG,
           let detail = DNGDetail(head: head, length: fileSize, sensor: CGSize(width: sensorWidth, height: sensorHeight)) {
            onTiledDNG(detail)
        }
        // DNG 1.7 may contain JPEG XL in both the camera data and rendered previews.
        // A LinearRaw tile is not display RGB. Accept only a complete, single-strip
        // sRGB preview described by an authenticated DNG directory.
        var candidateRanges: [(offset: Int, length: Int)] = []
        var slices = [JPEGSlice]()
        for ifd in allIFDs {
            let subfileType = ifd.tags[0x00FE]?.first ?? 1
            let compression = ifd.tags[0x0103]?.first ?? 0
            if compression == 52546, let version = rootIFD.tags[0xC612], version.count == 4,
               version[0] == 1, version[1] >= 7, ifd.tags[0x00FE] == [1],
               ifd.tags[0x0106] == [2], ifd.tags[0x0115] == [3], ifd.tags[0x0102] == [8, 8, 8],
               (ifd.tags[0x011C]?.first ?? 1) == 1, (ifd.tags[0xC71A]?.first ?? 2) == 2,
               let w = ifd.tags[0x0100]?.first, let h = ifd.tags[0x0101]?.first,
               MediaLimits.accepts(width: Int(w), height: Int(h), pixels: MediaLimits.previewPixels),
               let offsets = ifd.tags[0x0111], offsets.count == 1, let lengths = ifd.tags[0x0117], lengths.count == 1,
               offsets[0] >= 8, lengths[0] > 0, Int(offsets[0]) + Int(lengths[0]) <= fileSize,
               (ifd.tags[0x0116]?.first ?? h) >= h {
                slices.append(JPEGSlice(offset: Int(offsets[0]), length: Int(lengths[0]),
                                        width: Int(w), height: Int(h), isRenderedJXL: true))
            }
            if let jOff = ifd.tags[0x0201]?.first, let jLen = ifd.tags[0x0202]?.first,
               jLen > 2048, Int(jOff) + Int(jLen) <= fileSize {
                candidateRanges.append((Int(jOff), Int(jLen)))
            }
            if subfileType != 0, (compression == 6 || compression == 7),
               let offs = ifd.tags[0x0111], offs.count == 1,
               let lens = ifd.tags[0x0117], lens.count == 1,
               lens[0] > 2048, Int(offs[0]) + Int(lens[0]) <= fileSize {
                candidateRanges.append((Int(offs[0]), Int(lens[0])))
            }
        }

        slices += scanBaselineJPEGs(in: head)
        for range in candidateRanges {
            if slices.contains(where: { $0.offset == range.offset }) { continue }
            // Read the first 4 KiB of the candidate JPEG to verify it is a baseline/progressive
            // preview (SOF0/SOF1/SOF2) rather than a lossless RAW sensor strip (SOF3) and get its size.
            if let probe = try readBytes(offset: range.offset, length: min(4096, range.length)),
               let dims = baselineJPEGDimensions(in: probe) {
                slices.append(JPEGSlice(offset: range.offset, length: range.length,
                                        width: dims.width, height: dims.height))
            }
        }

        let result = try decodeViablePreview(
            slices: slices,
            maxPixelSize: maxPixelSize,
            minimumEdge: minimumEdge,
            orientation: orientation,
            sensorWidth: sensorWidth,
            sensorHeight: sensorHeight,
            metadata: metadata,
            readBytes: readBytes,
            currentBytesRead: { bytesRead },
            shouldContinue: shouldContinue
        )
        if oversized && result == nil {
            // Even without a supported RGB preview some DNGs contain a reduced
            // raw plane. Never fall through to a full-sized sensor decode here.
            guard shouldContinue() else { throw CancellationError() }
            if orientation == 1, let detail = DNGDetail(head: head, length: fileSize,
                                                        sensor: CGSize(width: sensorWidth, height: sensorHeight)),
               let image = detail.overviewImage(edge: maxPixelSize) {
                return ThumbnailResult(image: image, source: .full, bytesRead: bytesRead,
                                       sourceDimensions: (sensorWidth, sensorHeight), metadata: metadata)
            }
            throw MediaLimits.Limit.automatic
        }
        return result
    }

    // MARK: - Canon CR3 (ISO-BMFF / ftypcrx )

    @inline(__always)
    private static func beU16(_ data: Data, _ at: Int) -> UInt16 {
        let base = data.startIndex + at
        return (UInt16(data[base]) << 8) | UInt16(data[base + 1])
    }

    @inline(__always)
    private static func beU32(_ data: Data, _ at: Int) -> UInt32 {
        let base = data.startIndex + at
        return (UInt32(data[base]) << 24)
             | (UInt32(data[base + 1]) << 16)
             | (UInt32(data[base + 2]) << 8)
             | UInt32(data[base + 3])
    }

    @inline(__always)
    private static func beU64(_ data: Data, _ at: Int) -> UInt64 {
        (UInt64(beU32(data, at)) << 32) | UInt64(beU32(data, at + 4))
    }

    @inline(__always)
    private static func tiffU16(_ data: Data, _ at: Int, littleEndian: Bool) -> UInt16 {
        let base = data.startIndex + at
        let b0 = UInt16(data[base])
        let b1 = UInt16(data[base + 1])
        return littleEndian ? (b0 | (b1 << 8)) : ((b0 << 8) | b1)
    }

    @inline(__always)
    private static func tiffU32(_ data: Data, _ at: Int, littleEndian: Bool) -> UInt32 {
        let base = data.startIndex + at
        let b0 = UInt32(data[base])
        let b1 = UInt32(data[base + 1])
        let b2 = UInt32(data[base + 2])
        let b3 = UInt32(data[base + 3])
        return littleEndian ? (b0 | (b1 << 8) | (b2 << 16) | (b3 << 24))
                            : ((b0 << 24) | (b1 << 16) | (b2 << 8) | b3)
    }

    private static func isCR3Header(_ head: Data) -> Bool {
        guard head.count >= 16, beU32(head, 4) == 0x66747970 else { return false } // "ftyp"
        let ftypSize = Int(beU32(head, 0))
        guard ftypSize >= 16, ftypSize <= 256, ftypSize % 4 == 0 else { return false }
        let crxBrand: UInt32 = 0x63727820 // "crx "
        if beU32(head, 8) == crxBrand { return true }
        let limit = min(ftypSize, head.count)
        var pos = 16
        while pos + 4 <= limit {
            if beU32(head, pos) == crxBrand { return true }
            pos += 4
        }
        return false
    }

    private static func parseBMFFBox(in data: Data, at localOffset: Int,
                                     baseFileOffset: Int, containerFileEnd: Int) -> BMFFBox? {
        let remainingInContainer = containerFileEnd - baseFileOffset
        guard localOffset >= 0,
              localOffset + 8 <= data.count,
              localOffset + 8 <= remainingInContainer else { return nil }
        let rawSize = beU32(data, localOffset)
        let type = beU32(data, localOffset + 4)
        let headerLen: Int
        let boxSize: Int
        if rawSize == 0 {
            headerLen = 8
            boxSize = remainingInContainer - localOffset
        } else if rawSize == 1 {
            guard localOffset + 16 <= data.count,
                  localOffset + 16 <= remainingInContainer else { return nil }
            let size64 = beU64(data, localOffset + 8)
            guard size64 >= 16, size64 <= UInt64(remainingInContainer - localOffset) else { return nil }
            headerLen = 16
            boxSize = Int(size64)
        } else if rawSize >= 8 {
            guard Int(rawSize) <= remainingInContainer - localOffset else { return nil }
            headerLen = 8
            boxSize = Int(rawSize)
        } else {
            return nil
        }

        let uuid: [UInt8]?
        if type == 0x75756964 { // "uuid"
            guard boxSize >= headerLen + 16,
                  localOffset + headerLen + 16 <= data.count else { return nil }
            let start = data.startIndex + localOffset + headerLen
            uuid = Array(data[start..<(start + 16)])
        } else {
            uuid = nil
        }
        return BMFFBox(offset: baseFileOffset + localOffset, size: boxSize,
                       headerLength: headerLen, type: type, uuid: uuid)
    }

    static func parseStandaloneTIFF(_ tiffData: Data, requireAuthenticRoot: Bool,
                                    includeExif: Bool = false) -> IFDRecord? {
        guard tiffData.count >= 16 else { return nil }
        let b0 = tiffData[tiffData.startIndex]
        let b1 = tiffData[tiffData.startIndex + 1]
        let littleEndian: Bool
        if b0 == 0x49, b1 == 0x49 { littleEndian = true }
        else if b0 == 0x4D, b1 == 0x4D { littleEndian = false }
        else { return nil }

        guard tiffU16(tiffData, 2, littleEndian: littleEndian) == 42 else { return nil }
        let ifdOffset = Int(tiffU32(tiffData, 4, littleEndian: littleEndian))
        guard ifdOffset >= 8, ifdOffset + 14 <= tiffData.count else { return nil }

        func read(_ offset: Int, _ length: Int) -> Data? {
            guard offset >= 0, length > 0, offset + length <= tiffData.count else { return nil }
            let base = tiffData.startIndex + offset
            return tiffData.subdata(in: base..<(base + length))
        }
        guard var record = try? parseIFDBlock(at: ifdOffset, limitSize: tiffData.count, littleEndian: littleEndian,
                                              isRoot: requireAuthenticRoot, readBytes: read) else { return nil }
        if includeExif, let offset = record.tags[0x8769]?.first,
           let exif = try? parseIFDBlock(at: Int(offset), limitSize: tiffData.count, littleEndian: littleEndian,
                                         isRoot: false, readBytes: read) {
            record.metadata = record.metadata.merging(exif.metadata)
        }
        if includeExif, record.nextIFD >= 8, record.nextIFD != ifdOffset,
           let thumb = try? parseIFDBlock(at: record.nextIFD, limitSize: tiffData.count, littleEndian: littleEndian,
                                          isRoot: false, readBytes: read),
           (thumb.tags[0x0103]?.first ?? 6) == 6,
           let offset = thumb.tags[0x0201]?.first, let length = thumb.tags[0x0202]?.first,
           offset >= 8, length > 64, let jpeg = read(Int(offset), Int(length)),
           jpeg.suffix(2).elementsEqual([0xff, 0xd9]),
           let size = baselineJPEGDimensions(in: jpeg),
           MediaLimits.accepts(width: size.width, height: size.height, pixels: 4_000_000) {
            record.jpegThumbnail = jpeg
        }
        return record
    }

    /// Extracts Canon `.CR3` embedded JPEG previews (`PRVW` in top-level `uuid(eaf42b5e…)` or
    /// `JpgFromRaw` in `trak` #1 `CRAW`/`JPEG`) rotated by the verified `moov` → `CMT1` IFD0 orientation,
    /// skipping the multi-tens-of-megabytes `mdat` CRX sensor box without reading it.
    private static func extractCR3(source: ByteSource, head: Data, fileSize: Int, maxPixelSize: Int,
                                   minimumEdge: Int, initialBytesRead: Int, maximumBytes: Int,
                                   shouldContinue: () -> Bool) throws -> ThumbnailResult? {
        var bytesRead = initialBytesRead

        func readSlice(offset: Int, length: Int) throws -> Data? {
            guard offset >= 0, length > 0, offset + length <= fileSize else { return nil }
            if offset + length <= head.count {
                return head.subdata(in: offset..<(offset + length))
            }
            guard offset + length - max(offset, head.count) <= maximumBytes - bytesRead else { return nil }
            if offset < head.count {
                var combined = head.subdata(in: offset..<head.count)
                let remLen = (offset + length) - head.count
                let rem = try source.read(offset: head.count, limit: remLen, shouldContinue: shouldContinue)
                bytesRead += rem.count
                guard rem.count == remLen else { return nil }
                combined.append(rem)
                return combined
            }
            let chunk = try source.read(offset: offset, limit: length, shouldContinue: shouldContinue)
            bytesRead += chunk.count
            return chunk.count == length ? chunk : nil
        }

        // 1. Walk top-level ISO-BMFF boxes (at most 32-byte header reads when skipping past `mdat`).
        var moovBox: BMFFBox?
        var previewUUIDBoxes: [BMFFBox] = []
        var cursor = 0
        var boxSteps = 0
        while cursor + 8 <= fileSize, boxSteps < 64 {
            guard shouldContinue() else { throw CancellationError() }
            boxSteps += 1
            let hdrLen = min(32, fileSize - cursor)
            guard let hdr = try readSlice(offset: cursor, length: hdrLen),
                  let box = parseBMFFBox(in: hdr, at: 0, baseFileOffset: cursor, containerFileEnd: fileSize),
                  box.size > 0 else { break }
            if box.type == 0x6D6F6F76, moovBox == nil { // "moov"
                moovBox = box
            } else if box.uuid == canonPreviewUUID {
                previewUUIDBoxes.append(box)
            }
            cursor = box.endOffset
            // Standard Canon CR3 places both `moov` and `uuid(eaf42b5e…)` before `mdat`; once both
            // are located we never even need to read a 32-byte header past `mdat`.
            if moovBox != nil, !previewUUIDBoxes.isEmpty { break }
        }

        guard let moov = moovBox,
              moov.payloadLength >= 8,
              moov.size <= maxCR3MoovSize,
              let moovData = try readSlice(offset: moov.offset, length: moov.size) else {
            return nil
        }

        func childBoxes(of parent: BMFFBox) -> [BMFFBox] {
            var list: [BMFFBox] = []
            var pos = parent.payloadOffset
            var guardCount = 0
            while pos + 8 <= parent.endOffset, guardCount < 128 {
                guardCount += 1
                let local = pos - moov.offset
                guard local >= 0,
                      let child = parseBMFFBox(in: moovData, at: local,
                                               baseFileOffset: moov.offset,
                                               containerFileEnd: parent.endOffset),
                      child.size > 0,
                      child.endOffset <= moov.endOffset else { break }
                list.append(child)
                pos = child.endOffset
            }
            return list
        }

        // 2. Parse `moov` children: require verified `CMT1` IFD0 inside `uuid(85c0b687…)`.
        var cmt1IFD: IFDRecord?
        var cmt2IFD: IFDRecord?
        var slices: [JPEGSlice] = []
        var trackJPEGRanges: [(offset: Int, length: Int)] = []
        var fallbackTrackWidth = 0
        var fallbackTrackHeight = 0

        for child in childBoxes(of: moov) {
            if child.uuid == canonMoovUUID {
                for sub in childBoxes(of: child) {
                    let subLocal = sub.payloadOffset - moov.offset
                    guard subLocal >= 0, subLocal + sub.payloadLength <= moovData.count else { continue }
                    if sub.type == 0x434D5431 { // "CMT1" (IFD0)
                        let tiffSlice = moovData.subdata(in: subLocal..<(subLocal + sub.payloadLength))
                        cmt1IFD = parseStandaloneTIFF(tiffSlice, requireAuthenticRoot: true)
                    } else if sub.type == 0x434D5432 { // "CMT2" (ExifIFD)
                        let tiffSlice = moovData.subdata(in: subLocal..<(subLocal + sub.payloadLength))
                        cmt2IFD = parseStandaloneTIFF(tiffSlice, requireAuthenticRoot: false)
                    } else if sub.type == 0x54484D42, sub.payloadLength > 16 { // "THMB" (`>LHHLHH` = 16 B)
                        let declW = Int(beU16(moovData, subLocal + 4))
                        let declH = Int(beU16(moovData, subLocal + 6))
                        let jpegLen = Int(beU32(moovData, subLocal + 8))
                        let jpegFileOff = sub.payloadOffset + 16
                        if jpegLen > 512, jpegFileOff + jpegLen <= sub.endOffset {
                            let probeEnd = min(subLocal + 16 + 4096, subLocal + 16 + jpegLen)
                            let probe = moovData.subdata(in: (subLocal + 16)..<probeEnd)
                            if let dims = baselineJPEGDimensions(in: probe) {
                                slices.append(JPEGSlice(
                                    offset: jpegFileOff, length: jpegLen,
                                    width: dims.width > 0 ? dims.width : declW,
                                    height: dims.height > 0 ? dims.height : declH
                                ))
                            }
                        }
                    }
                }
            } else if child.type == 0x7472616B { // "trak": inspect for Track 1 `CRAW` + `JPEG` (`JpgFromRaw`)
                guard let mdia = childBoxes(of: child).first(where: { $0.type == 0x6D646961 }),
                      let minf = childBoxes(of: mdia).first(where: { $0.type == 0x6D696E66 }),
                      let stbl = childBoxes(of: minf).first(where: { $0.type == 0x7374626C }) else { continue }
                var isJPEGTrack = false
                var sampleLength = 0
                var chunkOffset: Int?
                for stBox in childBoxes(of: stbl) {
                    let local = stBox.payloadOffset - moov.offset
                    guard local >= 0, local + stBox.payloadLength <= moovData.count else { continue }
                    if stBox.type == 0x73747364, stBox.payloadLength >= 24 { // "stsd"
                        let entryCount = beU32(moovData, local + 4)
                        guard entryCount >= 1,
                              let entry = parseBMFFBox(in: moovData, at: local + 8,
                                                       baseFileOffset: moov.offset,
                                                       containerFileEnd: stBox.endOffset) else { continue }
                        let entryLocal = entry.offset - moov.offset
                        if entry.size >= 36, entryLocal + 36 <= moovData.count {
                            let w = Int(beU16(moovData, entryLocal + 32))
                            let h = Int(beU16(moovData, entryLocal + 34))
                            if w * h > fallbackTrackWidth * fallbackTrackHeight {
                                fallbackTrackWidth = w
                                fallbackTrackHeight = h
                            }
                        }
                        if entry.type == 0x6A706567 || entry.type == 0x6D6A7061 { // "jpeg" / "mjpa"
                            isJPEGTrack = true
                        } else if entry.type == 0x43524157, entry.size > 86 { // "CRAW"
                            // Canon VisualSampleEntry child atoms start at byte 86 (or 94) of the entry.
                            for hdrSize in [86, 94] where entry.offset + hdrSize + 8 <= entry.endOffset {
                                var subPos = entry.offset + hdrSize
                                var sawJPEG = false
                                var sawCMP1 = false
                                var validChain = false
                                while subPos + 8 <= entry.endOffset {
                                    guard let subAtom = parseBMFFBox(
                                        in: moovData, at: subPos - moov.offset,
                                        baseFileOffset: moov.offset, containerFileEnd: entry.endOffset
                                    ), subAtom.size > 0 else {
                                        validChain = false
                                        break
                                    }
                                    if subAtom.type == 0x4A504547 { sawJPEG = true } // "JPEG"
                                    if subAtom.type == 0x434D5031 { sawCMP1 = true } // "CMP1" (CRX RAW)
                                    subPos = subAtom.endOffset
                                    if subPos == entry.endOffset { validChain = true }
                                }
                                if validChain, sawJPEG, !sawCMP1 {
                                    isJPEGTrack = true
                                    break
                                }
                            }
                        }
                    } else if stBox.type == 0x7374737A, stBox.payloadLength >= 12 { // "stsz"
                        let fixedSize = Int(beU32(moovData, local + 4))
                        let count = Int(beU32(moovData, local + 8))
                        if fixedSize > 0 {
                            sampleLength = fixedSize
                        } else if count >= 1, stBox.payloadLength >= 16 {
                            sampleLength = Int(beU32(moovData, local + 12))
                        }
                    } else if stBox.type == 0x7374636F, stBox.payloadLength >= 12 { // "stco"
                        if beU32(moovData, local + 4) >= 1 {
                            chunkOffset = Int(beU32(moovData, local + 8))
                        }
                    } else if stBox.type == 0x636F3634, stBox.payloadLength >= 16 { // "co64"
                        if beU32(moovData, local + 4) >= 1 {
                            let off64 = beU64(moovData, local + 8)
                            if off64 <= UInt64(fileSize) { chunkOffset = Int(off64) }
                        }
                    }
                }
                if isJPEGTrack, let off = chunkOffset, sampleLength > 2048, off >= 0, off + sampleLength <= fileSize {
                    trackJPEGRanges.append((off, sampleLength))
                }
            }
        }

        // Strict authenticity gate: refuse malformed/unverified CR3 containers lacking a real CMT1 IFD0.
        guard let rootIFD = cmt1IFD else { return nil }

        let allIFDs = [rootIFD] + (cmt2IFD.map { [$0] } ?? [])
        let orientation: Int = {
            for ifd in allIFDs {
                if let raw = ifd.tags[0x0112]?.first, (1...8).contains(Int(raw)) { return Int(raw) }
            }
            return 1
        }()

        var sensorWidth = 0
        var sensorHeight = 0
        for ifd in allIFDs {
            let w = Int(ifd.tags[0x0100]?.first ?? ifd.tags[0xA002]?.first ?? 0)
            let h = Int(ifd.tags[0x0101]?.first ?? ifd.tags[0xA003]?.first ?? 0)
            if w > 0 && h > 0 && !MediaLimits.accepts(width: w, height: h) { throw MediaLimits.Limit.photo }
            if w * h > sensorWidth * sensorHeight {
                sensorWidth = w
                sensorHeight = h
            }
        }
        if sensorWidth == 0 || sensorHeight == 0 {
            sensorWidth = fallbackTrackWidth
            sensorHeight = fallbackTrackHeight
        }

        // 3. Extract `PRVW` JPEG slices from top-level `uuid(eaf42b5e-1c98-4b88-b9fb-b7dc406e4d16)`.
        for pBox in previewUUIDBoxes where pBox.payloadLength > 24 {
            guard let prefix = try readSlice(offset: pBox.payloadOffset,
                                             length: min(64, pBox.payloadLength)) else { continue }
            // Canon prefixes `PRVW` inside `uuid(eaf42b5e…)` with 8 bytes (`00 00 00 00 00 00 00 01`);
            // also accept direct child alignment at +0.
            for delta in [8, 0] where delta + 24 <= prefix.count {
                guard let prvw = parseBMFFBox(in: prefix, at: delta,
                                              baseFileOffset: pBox.payloadOffset,
                                              containerFileEnd: pBox.endOffset),
                      prvw.type == 0x50525657, // "PRVW"
                      prvw.payloadLength > 16 else { continue }
                let sPrvwLocal = prvw.payloadOffset - pBox.payloadOffset
                guard sPrvwLocal >= 0, sPrvwLocal + 16 <= prefix.count else { continue }
                // `S_PRVW` (`>LHHHHL`, 16 bytes): +6 width (u16), +8 height (u16), +12 jpegSize (u32).
                let declW = Int(beU16(prefix, sPrvwLocal + 6))
                let declH = Int(beU16(prefix, sPrvwLocal + 8))
                let jpegLen = Int(beU32(prefix, sPrvwLocal + 12))
                let jpegFileOff = prvw.payloadOffset + 16
                guard jpegLen > 2048,
                      jpegFileOff + jpegLen <= prvw.endOffset,
                      prvw.endOffset <= fileSize,
                      let probe = try readSlice(offset: jpegFileOff, length: min(4096, jpegLen)),
                      let dims = baselineJPEGDimensions(in: probe) else { continue }
                slices.append(JPEGSlice(
                    offset: jpegFileOff, length: jpegLen,
                    width: dims.width > 0 ? dims.width : declW,
                    height: dims.height > 0 ? dims.height : declH
                ))
                break
            }
        }

        // 4. Only probe `mdat` Track 1 `JpgFromRaw` when `PRVW` did not already satisfy the requested edge.
        let requiredShortEdge = max(minimumEdge, 320)
        let targetLongEdge = max(maxPixelSize, requiredShortEdge)
        let alreadyCoveredByPRVW = slices.contains {
            min($0.width, $0.height) >= requiredShortEdge && max($0.width, $0.height) >= targetLongEdge
        }
        if !alreadyCoveredByPRVW {
            for range in trackJPEGRanges where !slices.contains(where: { $0.offset == range.offset }) {
                if let probe = try readSlice(offset: range.offset, length: min(4096, range.length)),
                   let dims = baselineJPEGDimensions(in: probe) {
                    slices.append(JPEGSlice(offset: range.offset, length: range.length,
                                            width: dims.width, height: dims.height))
                }
            }
        }

        return try decodeViablePreview(
            slices: slices,
            maxPixelSize: maxPixelSize,
            minimumEdge: minimumEdge,
            orientation: orientation,
            sensorWidth: sensorWidth,
            sensorHeight: sensorHeight,
            metadata: cmt2IFD.map { rootIFD.metadata.merging($0.metadata) } ?? rootIFD.metadata,
            readBytes: readSlice,
            currentBytesRead: { bytesRead },
            shouldContinue: shouldContinue
        )
    }

    // MARK: - Shared TIFF IFD & Preview Orientation Helpers

    private static func tiffHeader(_ head: Data, fileSize: Int) -> (Bool, Int)? {
        guard head.count >= 8 else { return nil }
        let littleEndian: Bool
        if head[0] == 0x49, head[1] == 0x49 { littleEndian = true }
        else if head[0] == 0x4D, head[1] == 0x4D { littleEndian = false }
        else { return nil }

        let magic = tiffU16(head, 2, littleEndian: littleEndian)
        guard magic == 42 || magic == 0x0055 || magic == 0x4F52 || magic == 0x5352 else { return nil }
        let ifd0Offset = Int(tiffU32(head, 4, littleEndian: littleEndian))
        guard ifd0Offset >= 8, ifd0Offset + 14 <= fileSize else { return nil }
        return (littleEndian, ifd0Offset)
    }

    private struct Directory {
        let root: IFDRecord
        let records: [IFDRecord]
        let metadata: PhotoMetadata
        let width, height, orientation: Int
    }

    private static func directory(at ifd0Offset: Int, littleEndian: Bool, fileSize: Int,
                                  readBytes: (Int, Int) throws -> Data?) throws -> Directory? {
        guard let rootIFD = try parseIFDBlock(
            at: ifd0Offset, limitSize: fileSize, littleEndian: littleEndian,
            isRoot: true, readBytes: readBytes
        ) else { return nil }

        var allIFDs: [IFDRecord] = [rootIFD]
        var metadata = rootIFD.metadata
        if let subOffsets = rootIFD.tags[0x014A] {
            for sub in subOffsets.prefix(8) where Int(sub) >= 8 && Int(sub) < fileSize {
                if let parsed = try parseIFDBlock(
                    at: Int(sub), limitSize: fileSize, littleEndian: littleEndian,
                    isRoot: false, readBytes: readBytes
                ) {
                    allIFDs.append(parsed)
                }
            }
        }
        if let exifOffset = rootIFD.tags[0x8769]?.first, Int(exifOffset) >= 8, Int(exifOffset) < fileSize {
            if let parsed = try parseIFDBlock(
                at: Int(exifOffset), limitSize: fileSize, littleEndian: littleEndian,
                isRoot: false, readBytes: readBytes
            ) {
                allIFDs.append(parsed)
                metadata = metadata.merging(parsed.metadata)
            }
        }
        var nextIFDOffset = rootIFD.nextIFD
        var visitedIFDs: Set<Int> = [ifd0Offset]
        var chainSteps = 0
        while nextIFDOffset >= 8, nextIFDOffset < fileSize, chainSteps < 4,
              visitedIFDs.insert(nextIFDOffset).inserted {
            chainSteps += 1
            guard let parsed = try parseIFDBlock(
                at: nextIFDOffset, limitSize: fileSize, littleEndian: littleEndian,
                isRoot: false, readBytes: readBytes
            ) else { break }
            allIFDs.append(parsed)
            nextIFDOffset = parsed.nextIFD
        }

        let orientation: Int = {
            for ifd in allIFDs {
                if let raw = ifd.tags[0x0112]?.first, (1...8).contains(Int(raw)) { return Int(raw) }
            }
            return 1
        }()

        var sensorWidth = 0
        var sensorHeight = 0
        for ifd in allIFDs {
            let w = Int(ifd.tags[0x0100]?.first ?? ifd.tags[0xA002]?.first ?? 0)
            let h = Int(ifd.tags[0x0101]?.first ?? ifd.tags[0xA003]?.first ?? 0)
            if w > 0 && h > 0 && !MediaLimits.accepts(width: w, height: h) { throw MediaLimits.Limit.photo }
            if w * h > sensorWidth * sensorHeight {
                sensorWidth = w
                sensorHeight = h
            }
        }
        return Directory(root: rootIFD, records: allIFDs, metadata: metadata,
                         width: sensorWidth, height: sensorHeight, orientation: orientation)
    }

    /// Some Sony cameras store a rendered JPEG at the full EXIF output size.
    /// The raw plane includes sensor padding and can have a different aspect
    /// ratio. Never let a small preview or the lossless CFA strip stand in for it.
    static func fullSizeARWPreview(head: Data, file: PreviewFile, edge: Int) throws -> ThumbnailResult? {
        guard file.format == .arw, let (little, root) = tiffHeader(head, fileSize: file.length) else { return nil }
        // Limit index lookups to the existing prefix. Unknown layouts fall back
        // to the system RAW decoder with the same descriptor and read budget.
        let index = try directory(at: root, littleEndian: little, fileSize: file.length) { offset, count in
            guard offset >= 0, count > 0, offset <= head.count - count else { return nil }
            return head.subdata(in: offset..<(offset + count))
        }
        guard let index, index.root.tags[0xC612] == nil, index.root.tags[0x014A] != nil,
              let raw = index.records.first(where: { $0.tags[0x00FE] == [0] && $0.tags[0x0106] == [32803] }),
              let rawStart = raw.tags[0x0111], rawStart.count == 1,
              let rawLength = raw.tags[0x0117], rawLength.count == 1, rawLength[0] > 0,
              let exif = index.records.first(where: { $0.tags[0xA002] != nil && $0.tags[0xA003] != nil }),
              let w = exif.tags[0xA002]?.first, let h = exif.tags[0xA003]?.first,
              MediaLimits.accepts(width: Int(w), height: Int(h), pixels: MediaLimits.automaticPixels),
              let rendered = index.records.first(where: {
                  $0.tags[0x00FE] == [1] && $0.tags[0x0103] == [7] && $0.tags[0x0106] == [6] &&
                  $0.tags[0x0115] == [3] && $0.tags[0x0100] == [w] && $0.tags[0x0101] == [h]
              }),
              let start = rendered.tags[0x0201], start.count == 1, start[0] >= 8,
              let length = rendered.tags[0x0202], length.count == 1, length[0] > 0,
              Int(start[0]) + Int(length[0]) <= Int(rawStart[0]) else { return nil }
        guard Int(rawStart[0]) + Int(rawLength[0]) <= file.length else { throw CocoaError(.fileReadCorruptFile) }
        let slice = JPEGSlice(offset: Int(start[0]), length: Int(length[0]), width: Int(w), height: Int(h))
        return try decodeViablePreview(slices: [slice], maxPixelSize: edge, minimumEdge: 320,
            orientation: index.orientation, sensorWidth: slice.width, sensorHeight: slice.height,
            metadata: index.metadata, readBytes: { offset, count in
                let data = try file.bytes(at: offset, count: count)
                guard ThumbnailDecoder.isJPEG(data), data.suffix(2).elementsEqual([0xff, 0xd9]) else { return nil }
                return data
            }, currentBytesRead: { file.bytesRead }, shouldContinue: file.needed)
    }

    /// Reuse the RAW directory reader without decoding any image planes. Most
    /// TIFFs put IFD0 after the pixels. Batch nearby tags into one read and
    /// cap the number of distinct ranges even when the offsets are scattered.
    static func directoryInfo(head: Data, file: PreviewFile) throws
        -> (size: (Int, Int), metadata: PhotoMetadata)? {
        guard let (little, root) = tiffHeader(head, fileSize: file.length) else { return nil }
        var windows = [(start: Int, data: Data)]()
        let index = try directory(at: root, littleEndian: little, fileSize: file.length) { offset, count in
            guard offset >= 0, count > 0, offset <= file.length - count else { return nil }
            try file.check()
            if offset + count <= head.count { return head.subdata(in: offset..<(offset + count)) }
            if let window = windows.first(where: { offset >= $0.start && offset + count <= $0.start + $0.data.count }) {
                let start = offset - window.start
                return window.data.subdata(in: start..<(start + count))
            }
            guard windows.count < 12, count <= ifdWindowSize else { throw MediaLimits.Limit.readBudget }
            let block = try file.bytes(at: offset, count: min(ifdWindowSize, file.length - offset))
            windows.append((offset, block))
            return block.prefix(count)
        }
        guard let index, MediaLimits.accepts(width: index.width, height: index.height) else { return nil }
        let size = (5...8).contains(index.orientation) ? (index.height, index.width) : (index.width, index.height)
        return (size, index.metadata)
    }

    private static func parseIFDBlock(at offset: Int, limitSize: Int, littleEndian: Bool,
                                      isRoot: Bool,
                                      readBytes: (Int, Int) throws -> Data?) throws -> IFDRecord? {
        guard offset >= 8, offset + 14 <= limitSize,
              let header = try readBytes(offset, min(16, limitSize - offset)),
              header.count >= 2 else { return nil }
        let count = Int(tiffU16(header, 0, littleEndian: littleEndian))
        guard (1...256).contains(count) else { return nil }
        let totalBytes = 2 + count * 12 + 4
        guard offset + totalBytes <= limitSize,
              let block = try readBytes(offset, totalBytes) else { return nil }

        var record = IFDRecord()
        var previousTag: UInt16 = 0
        var ascendingViolations = 0
        for idx in 0..<count {
            let base = 2 + idx * 12
            let tag = tiffU16(block, base, littleEndian: littleEndian)
            let type = tiffU16(block, base + 2, littleEndian: littleEndian)
            let itemCount = Int(tiffU32(block, base + 4, littleEndian: littleEndian))
            if idx > 0, tag < previousTag { ascendingViolations += 1 }
            previousTag = tag
            if authenticRootTags.contains(tag) { record.authenticHits += 1 }
            // Validate the whole directory above, but never seek to fields
            // we do not consume (software, copyright, matrices, etc.).
            guard itemCount > 0, itemCount <= 64 else { continue }
            let unitSize: Int
            switch type {
            case 1 where tag == 0xC612 && itemCount == 4: unitSize = 1
            case 2 where tag == 0x0110 || tag == 0xA434 || tag == 0x9003: unitSize = 1
            case 3, 4:
                switch tag {
                case 0x00FE, 0x0100, 0x0101, 0x0102, 0x0103, 0x0106, 0x0111,
                     0x0112, 0x0115, 0x0116, 0x0117, 0x011C, 0x014A, 0x0201,
                     0x0202, 0x8769, 0xA002, 0xA003, 0xC71A, 0xC612:
                    unitSize = type == 3 ? 2 : 4
                default: continue
                }
            default: continue
            }
            let byteLen = unitSize * itemCount
            let valueData: Data?
            if byteLen <= 4 {
                valueData = block.subdata(in: (base + 8)..<(base + 8 + byteLen))
            } else {
                let valueOffset = Int(tiffU32(block, base + 8, littleEndian: littleEndian))
                valueData = try readBytes(valueOffset, byteLen)
            }
            guard let valueData else { continue }
            if type == 2 {
                let text = String(data: valueData.prefix { $0 != 0 }, encoding: .ascii)
                record.metadata = record.metadata.merging(PhotoMetadata(
                    camera: tag == 0x0110 ? text : nil, lens: tag == 0xA434 ? text : nil,
                    date: tag == 0x9003 ? text : nil))
                continue
            }
            var numbers: [UInt32] = []
            if type == 1 {
                numbers = valueData.map(UInt32.init)
            } else if type == 3 {
                for k in 0..<itemCount where k * 2 + 2 <= valueData.count {
                    numbers.append(UInt32(tiffU16(valueData, k * 2, littleEndian: littleEndian)))
                }
            } else if type == 4 {
                for k in 0..<itemCount where k * 4 + 4 <= valueData.count {
                    numbers.append(tiffU32(valueData, k * 4, littleEndian: littleEndian))
                }
            }
            if !numbers.isEmpty { record.tags[tag] = numbers }
        }
        // Reject synthetic/corrupt buffers masquerading as TIFF IFDs.
        if isRoot, (record.authenticHits == 0 || ascendingViolations > 2) {
            return nil
        }
        record.nextIFD = Int(tiffU32(block, 2 + count * 12, littleEndian: littleEndian))
        return record
    }

    private static func decodeViablePreview(slices: [JPEGSlice], maxPixelSize: Int, minimumEdge: Int,
                                            orientation: Int, sensorWidth: Int, sensorHeight: Int,
                                            metadata: PhotoMetadata,
                                            readBytes: (Int, Int) throws -> Data?,
                                            currentBytesRead: () -> Int,
                                            shouldContinue: () -> Bool) throws -> ThumbnailResult? {
        let requiredShortEdge = max(minimumEdge, 320)
        let targetLongEdge = max(maxPixelSize, requiredShortEdge)
        let viable = slices
            .filter {
                guard MediaLimits.accepts(width: $0.width, height: $0.height, pixels: MediaLimits.automaticPixels)
                else { return false }
                if min($0.width, $0.height) >= requiredShortEdge { return true }
                // A 1024 × 139 panorama fills a wall tile despite its very short edge.
                // Don't accept a cropped strip or a mask from an unrelated aspect ratio.
                let long = max(sensorWidth, sensorHeight), short = min(sensorWidth, sensorHeight)
                let edge = max($0.width, $0.height)
                guard short > 0, long > short * 2, edge >= max(requiredShortEdge, 512) else { return false }
                let expected = Double(short * edge) / Double(long)
                return abs(Double(min($0.width, $0.height)) - expected) <= max(1.5, expected * 0.02)
            }
            .sorted { lhs, rhs in
                let lhsCovers = max(lhs.width, lhs.height) >= targetLongEdge
                let rhsCovers = max(rhs.width, rhs.height) >= targetLongEdge
                if lhsCovers != rhsCovers { return lhsCovers }
                if lhsCovers {
                    if lhs.length != rhs.length { return lhs.length < rhs.length }
                    return lhs.width * lhs.height < rhs.width * rhs.height
                }
                return lhs.width * lhs.height > rhs.width * rhs.height
            }

        for candidate in viable.prefix(12) {
            guard shouldContinue() else { throw CancellationError() }
            guard candidate.length <= ThumbnailDecoder.maximumBufferedSourceBytes,
                  let jpegData = try readBytes(candidate.offset, candidate.length),
                  let source = CGImageSourceCreateWithData(jpegData as CFData,
                                                           [kCGImageSourceShouldCache: false] as CFDictionary),
                  CGImageSourceGetCount(source) > 0,
                  CGImageSourceGetType(source) as String? == (candidate.isRenderedJXL ? "public.jpeg-xl" : "public.jpeg"),
                  let actual = MediaLimits.dimensions(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]),
                  actual.width == candidate.width, actual.height == candidate.height,
                  !candidate.isRenderedJXL || CGImageSourceGetStatus(source) == .statusComplete,
                  let unrotated = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceCreateThumbnailWithTransform: false,
                      kCGImageSourceThumbnailMaxPixelSize: min(max(1, maxPixelSize),
                          PreviewDecoder.maximumEdge(for: CGSize(width: actual.width, height: actual.height))),
                      kCGImageSourceShouldCacheImmediately: true
                  ] as CFDictionary) else { continue }
            let isCompleteJPEG = jpegData.count == candidate.length
                && jpegData.count >= 2
                && jpegData[jpegData.endIndex - 2] == 0xFF
                && jpegData[jpegData.endIndex - 1] == 0xD9
                && CGImageSourceGetStatus(source) == .statusComplete
            guard candidate.isRenderedJXL || isCompleteJPEG || !ThumbnailDecoder.isPartlyBlack(unrotated) else { continue }

            let effectiveOrientation: Int
            if sensorWidth > 0, sensorHeight > 0, sensorWidth != sensorHeight, unrotated.width != unrotated.height {
                let sameAxisAsSensor = (sensorWidth > sensorHeight) == (unrotated.width > unrotated.height)
                if sameAxisAsSensor {
                    effectiveOrientation = orientation
                } else {
                    let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
                    effectiveOrientation = (props?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
                }
            } else {
                effectiveOrientation = orientation
            }

            guard let finalImage = orient(unrotated, exifOrientation: effectiveOrientation) else { continue }
            let orientedSourceDims: (width: Int, height: Int)?
            if sensorWidth > 0, sensorHeight > 0 {
                orientedSourceDims = (5...8).contains(orientation)
                    ? (sensorHeight, sensorWidth)
                    : (sensorWidth, sensorHeight)
            } else {
                orientedSourceDims = (finalImage.width, finalImage.height)
            }
            return ThumbnailResult(image: finalImage, source: .full, bytesRead: currentBytesRead(),
                                   sourceDimensions: orientedSourceDims, metadata: metadata)
        }
        return nil
    }

    private static func extractRAF(source: ByteSource, head: Data, fileSize: Int, maxPixelSize: Int,
                                   minimumEdge: Int, initialBytesRead: Int, maximumBytes: Int,
                                   shouldContinue: () -> Bool) throws -> ThumbnailResult? {
        guard head.count >= 92 else { return nil }
        func be32(_ at: Int) -> Int {
            (Int(head[at]) << 24) | (Int(head[at + 1]) << 16) | (Int(head[at + 2]) << 8) | Int(head[at + 3])
        }
        let offset = be32(84)
        let length = be32(88)
        guard offset >= 92, length > 2048, length <= ThumbnailDecoder.maximumBufferedSourceBytes,
              offset + length <= fileSize else { return nil }
        var totalRead = initialBytesRead
        let jpegData: Data
        if offset + length <= head.count {
            jpegData = head.subdata(in: offset..<(offset + length))
        } else {
            guard length <= maximumBytes - totalRead else { return nil }
            jpegData = try source.read(offset: offset, limit: length, shouldContinue: shouldContinue)
            totalRead += jpegData.count
        }
        guard jpegData.count == length,
              let source = CGImageSourceCreateWithData(jpegData as CFData,
                                                       [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              CGImageSourceGetType(source) as String? == "public.jpeg",
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let dimensions = ThumbnailDecoder.dimensions(properties),
              MediaLimits.accepts(width: dimensions.width, height: dimensions.height, pixels: MediaLimits.automaticPixels),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelSize),
                  kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary),
              min(dimensions.width, dimensions.height) >= max(minimumEdge, 320) else { return nil }
        // RAF's preview may itself be smaller than the sensor. Preserve its
        // verified oriented size, never the requested thumbnail dimensions.
        return ThumbnailResult(image: image, source: .full, bytesRead: totalRead,
                               sourceDimensions: dimensions,
                               metadata: PhotoMetadata(properties: properties))
    }

    /// Scans an in-memory buffer for complete baseline/progressive JPEGs (`SOF0/SOF1/SOF2`),
    /// explicitly ignoring `SOF3 (0xFFC3)` lossless-JPEG RAW sensor tiles.
    private static func scanBaselineJPEGs(in data: Data) -> [JPEGSlice] {
        var found: [JPEGSlice] = []
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            let count = raw.count
            var pos = 0
            while pos + 4 < count {
                guard bytes[pos] == 0xFF, bytes[pos + 1] == 0xD8, bytes[pos + 2] == 0xFF else {
                    pos += 1
                    continue
                }
                let start = pos
                var cur = start + 2
                var width = 0
                var height = 0
                var isLossless = false
                var end: Int?
                while cur + 2 <= count {
                    if bytes[cur] != 0xFF { break }
                    while cur < count, bytes[cur] == 0xFF { cur += 1 }
                    if cur >= count { break }
                    let marker = bytes[cur]
                    cur += 1
                    if marker == 0xD9 { end = cur; break }
                    if marker == 0xD8 || (0xD0...0xD7).contains(marker) { continue }
                    if cur + 2 > count { break }
                    let segLen = (Int(bytes[cur]) << 8) | Int(bytes[cur + 1])
                    if segLen < 2 || cur + segLen > count { break }
                    if marker == 0xC0 || marker == 0xC1 || marker == 0xC2, segLen >= 7 {
                        height = (Int(bytes[cur + 3]) << 8) | Int(bytes[cur + 4])
                        width = (Int(bytes[cur + 5]) << 8) | Int(bytes[cur + 6])
                    } else if marker == 0xC3 {
                        isLossless = true
                        break
                    }
                    cur += segLen
                    if marker == 0xDA {
                        // Entropy-coded scan data: advance to next non-stuffed marker.
                        while cur + 1 < count {
                            if bytes[cur] == 0xFF {
                                let next = bytes[cur + 1]
                                if next != 0x00, next != 0xFF, !(0xD0...0xD7).contains(next) { break }
                            }
                            cur += 1
                        }
                    }
                }
                if !isLossless, let end, width > 0, height > 0 {
                    found.append(JPEGSlice(offset: start, length: end - start, width: width, height: height))
                    pos = end
                } else {
                    pos = start + 3
                }
            }
        }
        return found
    }

    fileprivate static func baselineJPEGDimensions(in header: Data) -> (width: Int, height: Int)? {
        guard header.count > 16, header.starts(with: [0xFF, 0xD8, 0xFF]) else { return nil }
        return header.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> (Int, Int)? in
            guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            let count = raw.count
            var cur = 2
            while cur + 4 <= count {
                if bytes[cur] != 0xFF { return nil }
                while cur < count, bytes[cur] == 0xFF { cur += 1 }
                if cur >= count { return nil }
                let marker = bytes[cur]
                cur += 1
                if marker == 0xD9 || marker == 0xDA || marker == 0xC3 { return nil }
                if marker == 0x01 || marker == 0xD8 || (0xD0...0xD7).contains(marker) { continue }
                if cur + 2 > count { return nil }
                let segLen = (Int(bytes[cur]) << 8) | Int(bytes[cur + 1])
                if segLen < 2 { return nil }
                if (marker == 0xC0 || marker == 0xC1 || marker == 0xC2), cur + 7 <= count {
                    let h = (Int(bytes[cur + 3]) << 8) | Int(bytes[cur + 4])
                    let w = (Int(bytes[cur + 5]) << 8) | Int(bytes[cur + 6])
                    return (w > 0 && h > 0) ? (w, h) : nil
                }
                if cur + segLen > count { return nil }
                cur += segLen
            }
            return nil
        }
    }

    static func orient(_ image: CGImage, exifOrientation: Int) -> CGImage? {
        guard (2...8).contains(exifOrientation) else { return image }
        let swapAxes = (5...8).contains(exifOrientation)
        let width = swapAxes ? image.height : image.width
        let height = swapAxes ? image.width : image.height
        guard width > 0, height > 0,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil, width: width, height: height,
                  bitsPerComponent: 8, bytesPerRow: 0, space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              ) else { return nil }
        switch exifOrientation {
        case 2:
            context.translateBy(x: CGFloat(width), y: 0)
            context.scaleBy(x: -1, y: 1)
        case 3:
            context.translateBy(x: CGFloat(width), y: CGFloat(height))
            context.rotate(by: .pi)
        case 4:
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
        case 5:
            // EXIF's transpose uses a top-left origin; Quartz is bottom-left.
            context.concatenate(CGAffineTransform(a: 0, b: -1, c: -1, d: 0,
                                                  tx: CGFloat(width), ty: CGFloat(height)))
        case 6:
            context.translateBy(x: 0, y: CGFloat(height))
            context.rotate(by: -.pi / 2)
        case 7:
            context.concatenate(CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0))
        case 8:
            context.translateBy(x: CGFloat(width), y: 0)
            context.rotate(by: .pi / 2)
        default:
            break
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }
}

// MARK: - Network preview payloads

extension ThumbnailDecoder {
    /// The SSH helper supplies compressed bytes only. Keep JPEG validation,
    /// orientation and the image/metadata representation identical to SMB.
    static func sshPreview(_ packet: SSHLibraryReply, item: MediaItem, edge: Int,
                           needed: () -> Bool) throws -> ThumbnailResult? {
        guard needed() else { throw CancellationError() }
        if item.kind == .raw {
            return try RawPreviewExtractor.sshPreview(packet, fileSize: Int(item.size), edge: edge, needed: needed)
        }
        let data = packet.data
        guard item.kind == .image, data.count == item.size, data.count <= maximumBufferedSourceBytes,
              isJPEG(data), packet.header.offset == nil, packet.header.ranges == nil else { return nil }
        if data.count > networkReadBudget,
           let embedded = embeddedResult(in: data.prefix(networkReadBudget), edge: edge, usableAs: edge) {
            return ThumbnailResult(image: embedded.image, source: embedded.source, bytesRead: data.count,
                                   sourceDimensions: embedded.sourceDimensions, metadata: embedded.metadata)
        }
        guard needed() else { throw CancellationError() }
        // Return nil for anything that needs the normal file-backed helper.
        return downscaleComplete(data, edge: edge)
    }
}

extension RawPreviewExtractor {
    fileprivate static func sshPreview(_ packet: SSHLibraryReply, fileSize: Int, edge: Int,
                                       needed: () -> Bool) throws -> ThumbnailResult? {
        guard let offset = packet.header.offset, offset >= 8, offset < fileSize, let tagOffset = UInt32(exactly: offset),
              let ranges = packet.header.ranges, (1...256).contains(ranges.count) else { return nil }
        var sections = [Int: Data]()
        var cursor = 0
        for pair in ranges {
            guard pair.count == 2 else { return nil }
            let start = pair[0], count = pair[1]
            guard start >= 0, start < fileSize, count > 0, count <= fileSize - start,
                  count <= 128 * 1024 - cursor, count <= packet.data.count - cursor,
                  sections[start] == nil else { return nil }
            sections[start] = packet.data.subdata(in: cursor..<(cursor + count))
            cursor += count
        }
        let length = packet.data.count - cursor
        guard length > 2048, length <= ThumbnailDecoder.maximumBufferedSourceBytes, length <= fileSize - offset,
              let head = sections[0], let (little, root) = tiffHeader(head, fileSize: fileSize) else { return nil }

        let index = try directory(at: root, littleEndian: little, fileSize: fileSize) { start, count in
            guard needed() else { throw CancellationError() }
            guard let part = sections[start], count <= part.count else { throw SSHLibraryError.unavailable }
            return part.prefix(count)
        }
        guard let index, index.width > 0, index.height > 0,
              index.records.contains(where: { record in
                  let tags = record.tags
                  if tags[0x0201]?.first == tagOffset,
                     tags[0x0202]?.first == UInt32(length) { return true }
                  return tags[0x00FE]?.first != 0 && (tags[0x0103]?.first == 6 || tags[0x0103]?.first == 7) &&
                      tags[0x0111]?.count == 1 && tags[0x0117]?.count == 1 &&
                      tags[0x0111]?.first == tagOffset && tags[0x0117]?.first == UInt32(length)
              }) else { return nil }

        let jpeg = packet.data.subdata(in: cursor..<packet.data.count)
        guard jpeg.suffix(2).elementsEqual([0xff, 0xd9]), let size = baselineJPEGDimensions(in: jpeg) else { return nil }
        let slice = JPEGSlice(offset: offset, length: length, width: size.width, height: size.height)
        return try decodeViablePreview(slices: [slice], maxPixelSize: edge, minimumEdge: 320,
                                       orientation: index.orientation, sensorWidth: index.width, sensorHeight: index.height,
                                       metadata: index.metadata, readBytes: { _, _ in jpeg },
                                       currentBytesRead: { packet.data.count }, shouldContinue: needed)
    }
}
