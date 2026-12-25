import XCTest
import AppKit
import ImageIO
@testable import PhotoBrowser
@testable import PhotoBrowserCore

/// RAW 的方向：容器说什么，缩略图就得是什么。
///
/// 现场：同一次拍摄里"有些照片是正的、有些是歪的"，而 JPG 全都正常。原因是 RAW 把方向存在
/// **容器**里，内嵌的那张 JPEG 对自己报 `orientation = 1`：实测一只索尼机身的竖构图 DNG，
/// 容器是 8（顺时针 90°），内嵌预览是 1。抠出来的预览因此没被旋转——30 张里错 12 张。
///
/// 这些用例在真实目录上跑，挂载点不在时跳过。
final class RawOrientationTests: XCTestCase {
    private let folder = URL(fileURLWithPath: "/Volumes/RAW/2026/2026-08-15", isDirectory: true)

    private func sample(_ ext: String, limit: Int) throws -> [URL] {
        try XCTSkipUnless(FileManager.default.fileExists(atPath: folder.path),
                          "测试用的挂载点不在，跳过")
        let names = (try FileManager.default.contentsOfDirectory(atPath: folder.path))
            .filter { $0.uppercased().hasSuffix(".\(ext.uppercased())") }.sorted()
        try XCTSkipUnless(!names.isEmpty, "目录里没有 .\(ext)")
        return names.prefix(limit).map { folder.appendingPathComponent($0) }
    }

    /// 缩略图必须按文件头宣称的形状立起来。
    private func assertOrientation(_ urls: [URL], label: String) throws {
        var wrong: [String] = []
        for url in urls {
            guard let size = ThumbnailDecoder.pixelDimensions(of: url), size.height > 0 else { continue }
            let fileIsPortrait = Double(size.height) > Double(size.width) * 1.05
            let thumb = try ThumbnailDecoder.decode(url: url, maxPixelSize: 512)
            let thumbIsPortrait = Double(thumb.image.height) > Double(thumb.image.width) * 1.05
            if fileIsPortrait != thumbIsPortrait {
                wrong.append("\(url.lastPathComponent) 文件头 \(size.width)x\(size.height) "
                    + "→ 缩略图 \(thumb.image.width)x\(thumb.image.height)（\(thumb.source.rawValue)）")
            }
        }
        XCTAssertTrue(wrong.isEmpty,
                      "\(label) 的方向必须和文件头一致：\n" + wrong.prefix(8).joined(separator: "\n"))
    }

    func testJPGOrientationMatchesTheHeader() throws {
        try assertOrientation(try sample("JPG", limit: 30), label: "JPG")
    }

    func testDNGOrientationMatchesTheHeader() throws {
        try assertOrientation(try sample("DNG", limit: 30), label: "DNG")
    }

    /// 光"竖的还是竖的"不够：还要和"带方向变换的独立解码"长得一样，否则可能整体转了 180°。
    func testThumbnailsMatchAnIndependentOrientedDecode() throws {
        let urls = try sample("DNG", limit: 8)
        var worst = 0
        var worstName = ""
        for url in urls {
            let mine = try ThumbnailDecoder.decode(url: url, maxPixelSize: 512)
            let data = try Data(contentsOf: url, options: [.mappedIfSafe])
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let reference = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceThumbnailMaxPixelSize: 512,
                      kCGImageSourceShouldCacheImmediately: true
                  ] as CFDictionary) else { continue }
            let difference = zip(fingerprint(mine.image), fingerprint(reference))
                .map { abs($0 - $1) }.reduce(0, +) / 64
            if difference > worst { worst = difference; worstName = url.lastPathComponent }
        }
        XCTAssertLessThanOrEqual(worst, 28,
                                 "缩略图必须和带方向变换的独立解码一致（最差 \(worst) 来自 \(worstName)）")
    }

    /// 2026-08-01 的真实 DNG 把 IFD0 放在 40 MB 文件末尾，内嵌预览在头部 341 KB：
    /// 必须通过头部 + 尾部 64 KB IFD 窗口直接给出方向正确的缩略图，读取量不超过 1 MB。
    func testTailIFDDNGFolderDecodesOrientedPreviewWithinHeaderBudget() throws {
        let tailFolder = URL(fileURLWithPath: "/Volumes/RAW/2026/2026-08-01", isDirectory: true)
        try XCTSkipUnless(FileManager.default.fileExists(atPath: tailFolder.path),
                          "测试用的挂载点不在，跳过")
        let names = (try FileManager.default.contentsOfDirectory(atPath: tailFolder.path))
            .filter { $0.uppercased().hasSuffix(".DNG") }.sorted()
        try XCTSkipUnless(!names.isEmpty, "目录里没有 .DNG")
        let urls = names.prefix(8).map { tailFolder.appendingPathComponent($0) }

        var worst = 0
        var worstName = ""
        var maxBytes = 0
        for url in urls {
            let start = CACurrentMediaTime()
            let mine = try ThumbnailDecoder.decode(url: url, maxPixelSize: 512)
            let ms = (CACurrentMediaTime() - start) * 1000
            maxBytes = max(maxBytes, mine.bytesRead)
            XCTAssertLessThanOrEqual(mine.bytesRead, 1024 * 1024,
                                     "\(url.lastPathComponent) 不得整文件读取（实读 \(mine.bytesRead) 字节，耗时 \(String(format: "%.1f", ms)) ms）")
            if let headerSize = ThumbnailDecoder.pixelDimensions(of: url), headerSize.height > 0 {
                let fileIsPortrait = Double(headerSize.height) > Double(headerSize.width) * 1.05
                let thumbIsPortrait = Double(mine.image.height) > Double(mine.image.width) * 1.05
                XCTAssertEqual(fileIsPortrait, thumbIsPortrait, "\(url.lastPathComponent) 竖横方向必须与文件头一致")
            }
            let data = try Data(contentsOf: url, options: [.mappedIfSafe])
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let reference = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceThumbnailMaxPixelSize: 512,
                      kCGImageSourceShouldCacheImmediately: true
                  ] as CFDictionary) else { continue }
            let difference = zip(fingerprint(mine.image), fingerprint(reference))
                .map { abs($0 - $1) }.reduce(0, +) / 64
            if difference > worst { worst = difference; worstName = url.lastPathComponent }
        }
        print("TAIL_IFD_DNG count=\(urls.count) maxBytesRead=\(maxBytes) worstDiff=\(worst)(\(worstName))")
        XCTAssertLessThanOrEqual(worst, 28,
                                 "尾部 IFD0 的 DNG 内嵌预览方向必须与完整解码一致（最差 \(worst) 来自 \(worstName)）")
    }

    /// 8×8 灰度指纹，比逐像素稳。
    private func fingerprint(_ image: CGImage) -> [Int] {
        var pixels = [UInt8](repeating: 0, count: 64)
        pixels.withUnsafeMutableBytes { raw in
            if let context = CGContext(data: raw.baseAddress, width: 8, height: 8,
                                       bitsPerComponent: 8, bytesPerRow: 8,
                                       space: CGColorSpaceCreateDeviceGray(),
                                       bitmapInfo: CGImageAlphaInfo.none.rawValue) {
                context.interpolationQuality = .medium
                context.draw(image, in: CGRect(x: 0, y: 0, width: 8, height: 8))
            }
        }
        return pixels.map { Int($0) }
    }
}
