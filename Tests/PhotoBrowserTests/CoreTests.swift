import XCTest
import AppKit
import ImageIO
import UniformTypeIdentifiers
@testable import PhotoBrowserCore

/// Core behaviour that phase A must not regress while the UI shell is rebuilt:
/// enumeration, media classification, waterfall geometry and neighbour order.
final class CoreTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PhotoBrowserCoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    // MARK: - Fixtures

    @discardableResult
    private func writeJPEG(_ name: String, width: Int = 240, height: Int = 160) throws -> URL {
        let url = root.appendingPathComponent(name)
        // Core Graphics rather than NSGraphicsContext drawing: a bitmap graphics context is nil
        // outside a view's draw cycle, and filling a rect with no current context traps. Tests
        // must not depend on the window server either.
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.15, green: 0.62, blue: 0.62, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())

        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
            url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image,
            [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination), "JPEG 夹具写入失败：\(name)")
        return url
    }

    // MARK: - Enumeration

    func testScanReturnsEveryEntryIncludingSubdirectories() throws {
        try writeJPEG("a.jpg")
        try writeJPEG("b.JPEG")
        try Data("not really a movie".utf8).write(to: root.appendingPathComponent("clip.mov"))
        try Data().write(to: root.appendingPathComponent("ignored.txt"))
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("subfolder"), withIntermediateDirectories: true)

        let items = try MediaEnumerator.scan(root)
        let names = Set(items.map(\.name))

        // Enumeration describes the directory; it does not pre-filter to media only.
        XCTAssertTrue(names.isSuperset(of: ["a.jpg", "b.JPEG", "clip.mov", "ignored.txt", "subfolder"]),
                      "枚举结果缺少条目：\(names.sorted())")

        let subfolder = try XCTUnwrap(items.first { $0.name == "subfolder" })
        XCTAssertTrue(subfolder.isDirectory, "子目录必须标记为目录，否则无法进入")

        let movie = try XCTUnwrap(items.first { $0.name == "clip.mov" })
        XCTAssertEqual(movie.kind, .video)
        XCTAssertFalse(movie.isDirectory)

        let image = try XCTUnwrap(items.first { $0.name == "a.jpg" })
        XCTAssertEqual(image.kind, .image)
        XCTAssertGreaterThan(image.size, 0, "枚举必须带回文件大小")
    }

    func testScanRejectsMissingDirectoryInsteadOfReturningEmptyList() {
        let missing = root.appendingPathComponent("does-not-exist", isDirectory: true)
        XCTAssertThrowsError(try MediaEnumerator.scan(missing),
                             "目录不可访问必须抛错，不能返回空列表冒充空目录")
    }

    func testMediaKindClassification() {
        XCTAssertEqual(MediaKind(extension: "JPG"), .image)
        XCTAssertEqual(MediaKind(extension: "heic"), .image)
        XCTAssertEqual(MediaKind(extension: "CR3"), .raw)
        XCTAssertTrue(MediaKind(extension: "CR3").isDisplayable, "RAW 应当可进入大图并参与方向键翻页")
        XCTAssertEqual(MediaKind(extension: "mov"), .video)
        XCTAssertFalse(MediaKind(extension: "mp3").isDisplayable, "纯音频无静态画面，不作为视觉翻页目标")
        XCTAssertFalse(MediaKind(extension: "txt").isMedia)
        XCTAssertFalse(MediaKind(extension: "txt").isDisplayable)
    }

    // MARK: - Neighbours

    func testNeighboursStayInsideBounds() {
        XCTAssertEqual(PhotoLibrary.neighbors(index: 0, count: 10, direction: 1, ahead: 1, behind: 1), [0, 1])
        XCTAssertEqual(PhotoLibrary.neighbors(index: 9, count: 10, direction: 1, ahead: 1, behind: 1), [9, 8])
        XCTAssertEqual(PhotoLibrary.neighbors(index: 5, count: 0, direction: 1, ahead: 1, behind: 1), [])
    }
}
