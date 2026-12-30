import AVFoundation
import XCTest
import AppKit
import ImageIO
import UniformTypeIdentifiers
@testable import PhotoBrowser
@testable import PhotoBrowserCore

/// Shared fixture for the tests that drive a real `BrowserController`.
///
/// Each case gets its own temporary directory: `root` holds the fixtures, `library` is a browsable
/// folder with twelve pictures, a subfolder, a hidden file and video files. Tests that need a
/// different listing build it under `root` with `writeJPEG`.
class WallTestCase: XCTestCase {
    var root: URL!
    var library: URL!
    let fm = FileManager.default

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PhotoBrowserWall-\(UUID().uuidString)", isDirectory: true)
        library = root.appendingPathComponent("Photos", isDirectory: true)
        try fm.createDirectory(at: library, withIntermediateDirectories: true)
        for number in [10, 2, 1, 3, 4, 5, 6, 7, 8, 9, 11, 12] {
            // Photo2 is uppercase .JPEG on purpose: the listing must treat extensions case-insensitively.
            try writeJPEG(library.appendingPathComponent("Photo\(number).\(number == 2 ? "JPEG" : "jpg")"),
                          number: number)
        }
        // A non-media file the preview path cannot display: navigation must step over it.
        try Data().write(to: library.appendingPathComponent("ignored.txt"))
        try Data().write(to: library.appendingPathComponent(".hidden.jpg"))
        try fm.createDirectory(at: library.appendingPathComponent("folder.jpg"),
                               withIntermediateDirectories: true)
        // No video in this fixture: the first and last thing the app selects in a folder must be
        // a picture, and `ignored.txt` already covers "step over something that cannot be shown".
        // The video paths build their own files where they need one.
    }

    override func tearDownWithError() throws {
        if let root { try? fm.removeItem(at: root) }
    }

    // MARK: - Helpers

    /// A real JPEG on disk, drawn rather than copied, so decoding it exercises the real path.
    @discardableResult
    func writeJPEG(_ url: URL, width: Int = 1200, height: Int = 800, number: Int = 0) throws -> URL {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let hue = CGFloat((number % 12)) / 12
        context.setFillColor(NSColor(hue: hue, saturation: 0.5, brightness: 0.8, alpha: 1).cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // 两块对比明显的色块，让"这张图有没有内容"这种检查看得出来；同目录里两张图也不会一样。
        context.setFillColor(NSColor(hue: hue, saturation: 1.0, brightness: 0.15, alpha: 1).cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height / 2))
        context.setFillColor(NSColor(hue: hue, saturation: 0.05, brightness: 0.95, alpha: 1).cgColor)
        context.fill(CGRect(x: width / 2, y: 0, width: width / 2, height: height / 2))
        let image = try XCTUnwrap(context.makeImage())
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
            url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    /// 拼贴里某一格的平均颜色，用来判断它画的是谁、以及四象限是否真的各占一角。
    func averageOfQuadrant(_ image: CGImage, column: Int, row: Int) -> (red: Double, green: Double, blue: Double)? {
        let side = image.width / 2
        guard side > 2, let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: -CGFloat(column * side), y: -CGFloat(row * side),
                                       width: CGFloat(image.width), height: CGFloat(image.height)))
        guard let data = context.data else { return nil }
        let bytes = data.bindMemory(to: UInt8.self, capacity: context.bytesPerRow * side)
        var totals = (0.0, 0.0, 0.0)
        var count = 0.0
        // 只看中心区域，避开边缘插值。
        for y in (side / 4)..<(side * 3 / 4) {
            for x in (side / 4)..<(side * 3 / 4) {
                let offset = y * context.bytesPerRow + x * 4
                totals.0 += Double(bytes[offset])
                totals.1 += Double(bytes[offset + 1])
                totals.2 += Double(bytes[offset + 2])
                count += 1
            }
        }
        guard count > 0 else { return nil }
        return (totals.0 / count, totals.1 / count, totals.2 / count)
    }

    /// Waits on the main run loop, which is where the pipelines deliver their results.
    @discardableResult
    func spin(seconds: TimeInterval = 10, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }
}

/// Real libraries are opt-in. Do not probe a disconnected share during ordinary tests.
func cameraFixtureFolder(_ variable: String = "RAWGLANCE_CAMERA_SAMPLES") throws -> URL {
    guard let path = ProcessInfo.processInfo.environment[variable], path.hasPrefix("/") else {
        throw XCTSkip("真实素材未配置，请设置 \(variable) 为绝对目录路径")
    }
    let folder = URL(fileURLWithPath: path, isDirectory: true)
    var directory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &directory), directory.boolValue else {
        throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: path])
    }
    return folder
}

extension WallTestCase {
    /// A real, tiny H.264 clip: the video paths must be exercised against a file AVFoundation can
    /// actually open, not a stub with the right extension.
    @discardableResult
    func makeVideo(in folder: URL? = nil, named name: String, seconds: Int,
                           size: CGSize = CGSize(width: 320, height: 180)) throws -> URL {
        let directory = folder ?? root!
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: name.hasSuffix(".mp4") ? .mp4 : .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height)
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
            sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
                                          kCVPixelBufferWidthKey as String: Int(size.width),
                                          kCVPixelBufferHeightKey as String: Int(size.height)])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let frames = seconds * 12
        for frame in 0..<frames {
            XCTAssertTrue(spin { input.isReadyForMoreMediaData })
            var buffer: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(adaptor.pixelBufferPool), &buffer),
                           kCVReturnSuccess)
            let pixels = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            // 每一帧颜色不同，这样"取到的是哪一帧"也能看出来。
            memset(CVPixelBufferGetBaseAddress(pixels), Int32(40 + frame * 200 / max(1, frames)),
                   CVPixelBufferGetDataSize(pixels))
            CVPixelBufferUnlockBaseAddress(pixels, [])
            XCTAssertTrue(adaptor.append(pixels, withPresentationTime: CMTime(value: Int64(frame), timescale: 12)))
        }
        input.markAsFinished()
        let done = expectation(description: "video fixture encoded")
        writer.finishWriting { done.fulfill() }
        wait(for: [done], timeout: 30)
        XCTAssertEqual(writer.status, .completed)
        return url
    }
}
