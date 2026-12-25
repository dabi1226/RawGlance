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

    public init(image: CGImage, isQuick: Bool = false) {
        self.image = image
        self.isQuick = isQuick
    }
}

public enum PreviewDecoder {
    public static func decode(url: URL, maxPixelSize: Int) throws -> DecodedPreview {
        try autoreleasepool {
            let cacheOff = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let urlSource = CGImageSourceCreateWithURL(url as CFURL, cacheOff) else {
                throw failure("无法读取图片（文件可能已移动或网络已断开）")
            }
            if let decoded = try decode(source: urlSource, maxPixelSize: maxPixelSize) {
                return decoded
            }
            // CGImageSourceCreateWithURL uses the filename extension as a type hint, which fails
            // when a file's actual magic bytes differ (e.g. a TIFF/JPEG saved with a RAW/wrong extension).
            if let data = try? Data(contentsOf: url, options: [.mappedIfSafe]),
               let dataSource = CGImageSourceCreateWithData(data as CFData, cacheOff),
               let decoded = try decode(source: dataSource, maxPixelSize: maxPixelSize) {
                return decoded
            }
            throw failure("图片损坏或无法解码")
        }
    }

    private static func decode(source: CGImageSource, maxPixelSize: Int) throws -> DecodedPreview? {
        guard CGImageSourceGetCount(source) > 0 else { return nil }
        // Bound the output allocation even for square images at a high zoom level.
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 1
        let height = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 1
        let ratio = max(width, height) / max(1, min(width, height))
        let boundedEdge = min(max(1, maxPixelSize), Int(sqrt(24_000_000 * ratio)))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: boundedEdge,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        if thumbnail.colorSpace?.name == CGColorSpace.sRGB, thumbnail.bitsPerComponent == 8 {
            return DecodedPreview(image: thumbnail)
        }
        return try resize(image: thumbnail, maxPixelSize: boundedEdge)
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
        else { throw failure("无法生成预览") }
        bitmap.interpolationQuality = .high
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let decoded = bitmap.makeImage() else { throw failure("无法生成预览") }
        return DecodedPreview(image: decoded)
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "PhotoBrowser.Preview", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
