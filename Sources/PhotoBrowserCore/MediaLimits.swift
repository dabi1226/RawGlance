import CoreGraphics
import Foundation
import ImageIO

/// Limits are for preview work. Files remain in the listing even when a decoder refuses them.
public enum MediaLimits {
    static let pngEnd: [UInt8] = [0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130]
    public static let photoBytes: Int64 = 8 * 1024 * 1024 * 1024
    static func readByteLimit(network: Bool, thumbnail: Bool) -> Int {
        network ? (thumbnail ? 32 : 512) * 1024 * 1024 : Int(photoBytes)
    }

    public static let photoSide = 131_072
    public static let photoPixels = 512_000_000
    public static let automaticPixels = 160_000_000
    public static let previewPixels = 24_000_000
    public static let previewSide = 8_192
    public static let stripSide = 16_384
    public static let movieLongSide = 8_192
    public static let movieShortSide = 4_320

    public enum Limit: LocalizedError {
        case photo, automatic, video, timedOut, memory, readBudget
        public var errorDescription: String? {
            switch self {
            case .photo: return L("图片超出预览上限")
            case .automatic: return L("图片过大，未找到可用的内嵌预览")
            case .video: return L("视频尺寸超出 8K 预览上限")
            case .memory: return L("解码所需内存超出预览预算")
            case .readBudget: return L("已达到本次预览的读取上限")
            case .timedOut: return L("读取超时，已停止本次预览")
            }
        }
    }

    /// Check each side before multiplying dimensions supplied by an untrusted file.
    static func accepts(width: Int, height: Int, pixels: Int = photoPixels) -> Bool {
        width > 0 && height > 0 && width <= photoSide && height <= photoSide && width <= pixels / height
    }

    static func dimensions(_ properties: [CFString: Any]?) -> (width: Int, height: Int)? {
        guard let width = properties?[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties?[kCGImagePropertyPixelHeight] as? NSNumber,
              let w = Int(exactly: width), let h = Int(exactly: height), accepts(width: w, height: h)
        else { return nil }
        return (w, h)
    }

    static func primarySize(_ properties: [CFString: Any]?, type: String?) throws -> (width: Int, height: Int) {
        guard let size = dimensions(properties) else { throw Limit.photo }
        // Baseline JPEG has a native downsample path. Other formats can
        // expand the entire raster before producing a small thumbnail.
        if !accepts(width: size.width, height: size.height, pixels: automaticPixels), type != "public.jpeg" {
            throw Limit.automatic
        }
        return size
    }

    public static func previewSide(for size: CGSize?) -> Int {
        if let size, min(size.width, size.height) <= 16 { return stripSide }
        return previewSide
    }

    public static func acceptsVideo(_ size: CGSize) -> Bool {
        let w = abs(size.width), h = abs(size.height)
        return w.isFinite && h.isFinite && min(w, h) >= 1 &&
            max(w, h) <= CGFloat(movieLongSide) && min(w, h) <= CGFloat(movieShortSide)
    }
}
