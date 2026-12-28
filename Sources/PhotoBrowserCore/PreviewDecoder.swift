import Foundation
import CoreGraphics
import ImageIO

public final class DecodedPreview {
    public let image: CGImage
    public var cost: Int { image.bytesPerRow * image.height }
    /// True when these pixels are the file's own small embedded thumbnail rather than a decode of
    /// the image. The waterfall shows one immediately and replaces it as soon as the real decode
    /// lands, so a quick preview is never treated as the finished answer.
    public let isQuick: Bool

    public let metadata: PhotoMetadata?
    /// ImageIO's original raster size, after orientation. A thumbnail or
    /// converted preview alone cannot tell us the dimensions of its source.
    public let sourcePixelSize: CGSize?

    public init(image: CGImage, isQuick: Bool = false, metadata: PhotoMetadata? = nil, sourcePixelSize: CGSize? = nil) {
        self.metadata = metadata
        self.sourcePixelSize = sourcePixelSize
        self.image = image
        self.isQuick = isQuick
    }
}

public enum PreviewDecoder {
    public static func decode(url: URL, maxPixelSize: Int) throws -> DecodedPreview {
        try autoreleasepool {
            guard MediaEnumerator.isRegularFile(url) else {
                throw failure(L("无法读取图片（文件可能已移动或网络已断开）"))
            }
            let cacheOff = [kCGImageSourceShouldCache: false] as CFDictionary
            let urlSource = CGImageSourceCreateWithURL(url as CFURL, cacheOff)
            if let urlSource, let decoded = try decode(source: urlSource, maxPixelSize: maxPixelSize) {
                return decoded
            }
            // CGImageSourceCreateWithURL uses the filename extension as a type hint, which fails
            // when a file's actual magic bytes differ (e.g. a TIFF/JPEG saved with a RAW/wrong extension).
            // Retry once from a file-backed provider. Data(mappedIfSafe:) may allocate the entire
            // file on a network volume when memory mapping isn't available.
            if let provider = CGDataProvider(url: url as CFURL),
               let dataSource = CGImageSourceCreateWithDataProvider(provider, cacheOff),
               let decoded = try decode(source: dataSource, maxPixelSize: maxPixelSize) {
                return decoded
            }
            if urlSource == nil {
                throw failure(L("无法读取图片（文件可能已移动或网络已断开）"))
            }
            throw failure(L("图片损坏或无法解码"))
        }
    }

    private static func decode(source: CGImageSource, maxPixelSize: Int) throws -> DecodedPreview? {
        guard CGImageSourceGetCount(source) > 0 else { return nil }
        // Bound the output allocation even for square images at a high zoom level.
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let original = properties.flatMap(sourcePixelSize)
        let boundedEdge = min(max(1, maxPixelSize), maximumEdge(for: original))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: boundedEdge,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        let metadata = properties.map { PhotoMetadata(properties: $0) }
        if thumbnail.colorSpace?.name == CGColorSpace.sRGB, thumbnail.bitsPerComponent == 8 {
            return DecodedPreview(image: thumbnail, metadata: metadata, sourcePixelSize: original)
        }
        let resized = try resize(image: thumbnail, maxPixelSize: boundedEdge)
        return DecodedPreview(image: resized.image, metadata: metadata, sourcePixelSize: original)
    }

    private static func sourcePixelSize(_ properties: [CFString: Any]) -> CGSize? {
        guard let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else { return nil }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        return (5...8).contains(orientation)
            ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }

    public static func maximumEdge(for size: CGSize?) -> Int {
        guard let size, size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return Int(sqrt(24_000_000.0)) }
        let ratio = max(size.width, size.height) / max(1, min(size.width, size.height))
        return Int(min(CGFloat(Int32.max), sqrt(24_000_000 * ratio)))
    }

    /// Independent storage prevents thumbnails from retaining the full preview bitmap.
    public static func resize(image: CGImage, maxPixelSize: Int) throws -> DecodedPreview {
        let scale = min(1, Double(max(1, maxPixelSize)) / Double(max(image.width, image.height)))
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
