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

    func testSpecialEntriesCannotOccupyMediaWorkersOrCollageSlots() throws {
        let photo = try writeJPEG("real.JPG")
        let link = root.appendingPathComponent("linked.jpg")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: photo)
        let pipe = root.appendingPathComponent("channel.JPG")
        for name in ["channel.JPG", "stream.dng", "sound.wav", "clip.MOV"] {
            XCTAssertEqual(mkfifo(root.appendingPathComponent(name).path, 0o600), 0)
        }
        let indirect = root.appendingPathComponent("link-to-pipe.jpg")
        try FileManager.default.createSymbolicLink(at: indirect, withDestinationURL: pipe)
        XCTAssertFalse(MediaEnumerator.isRegularFile(pipe))
        XCTAssertFalse(MediaEnumerator.isRegularFile(indirect))
        XCTAssertTrue(MediaEnumerator.isRegularFile(link))
        let fallback: MediaEnumerator.BatchReader = { _, _, _, _ in errno = ENOTSUP; return -1 }
        let normal = Set(["real.JPG", "linked.jpg"])
        for items in [try MediaEnumerator.scan(root, volume: .local),
                      try MediaEnumerator.read(root, volume: .network, readBatch: fallback)] {
            XCTAssertEqual(items.count, 7)
            XCTAssertEqual(Set(items.filter { $0.kind.isMedia }.map(\.name)), normal)
        }
        XCTAssertEqual(Set(try MediaEnumerator.sample(root, count: 8).map(\.name)), normal)
        XCTAssertEqual(Set(try MediaEnumerator.read(root, volume: .network, sampleLimit: 8,
                                                    readBatch: fallback).map(\.name)), normal)
        XCTAssertNoThrow(try PreviewDecoder.decode(url: link, maxPixelSize: 120))
    }

    func testScanRejectsMissingDirectoryInsteadOfReturningEmptyList() {
        let missing = root.appendingPathComponent("does-not-exist", isDirectory: true)
        XCTAssertThrowsError(try MediaEnumerator.scan(missing),
                             "目录不可访问必须抛错，不能返回空列表冒充空目录")
    }

    func testSlowPartialConsumerDoesNotTriggerAnImmediateSecondPrefixSort() throws {
        for i in 0..<24 {
            try Data([1]).write(to: root.appendingPathComponent("\(i).txt"))
        }
        var batches = 0, partials = 0
        let items = try MediaEnumerator.read(root, volume: .network, firstBatchSize: 1,
            onPartial: { _ in
                partials += 1
                if partials == 1 { Thread.sleep(forTimeInterval: 0.28) }
            }, readBatch: { fd, attrs, buffer, capacity in
                if batches == 0 { Thread.sleep(forTimeInterval: 0.045) }
                batches += 1
                return getattrlistbulk(fd, &attrs, buffer, min(capacity, 512), 0)
            })
        XCTAssertGreaterThan(batches, 2)
        XCTAssertEqual(partials, 1)
        XCTAssertEqual(items.count, 24)
    }

    func testInterruptedEnumerationRetriesButIOFailureDoesNotPublishPartialResults() throws {
        try writeJPEG("1.jpg")
        var calls = 0
        XCTAssertThrowsError(try MediaEnumerator.read(root, volume: .network) { fd, attrs, buffer, capacity in
            calls += 1
            if calls == 1 { errno = EINTR; return -1 }
            if calls == 2 { return getattrlistbulk(fd, &attrs, buffer, capacity, 0) }
            errno = EIO
            return -1
        }) { XCTAssertEqual(($0 as NSError).code, Int(EIO)) }
        XCTAssertEqual(calls, 3)
    }

    func testInvalidUTF8NameDoesNotHideOtherFilesOrCreateALossyPath() throws {
        for name in ["bad.jpg", "safe.jpg", "�ad.jpg"] {
            try Data([1]).write(to: root.appendingPathComponent(name))
        }
        var altered = 0
        let items = try MediaEnumerator.read(root, volume: .network) { fd, attrs, buffer, capacity in
            let count = getattrlistbulk(fd, &attrs, buffer, capacity, 0)
            var pos = 0
            for _ in 0..<max(0, count) {
                let ref = pos + 4 + MemoryLayout<attribute_set_t>.size
                let offset = buffer.loadUnaligned(fromByteOffset: ref, as: Int32.self)
                let address = buffer.advanced(by: ref + Int(offset))
                if String(cString: address.assumingMemoryBound(to: CChar.self)) == "bad.jpg" {
                    address.storeBytes(of: UInt8(0xff), as: UInt8.self)
                    altered += 1
                }
                pos += Int(buffer.loadUnaligned(fromByteOffset: pos, as: UInt32.self))
            }
            return count
        }
        XCTAssertEqual(altered, 1)
        XCTAssertEqual(items.map(\.name).sorted(), ["safe.jpg", "�ad.jpg"])
    }

    func testBrokenBatchLengthsAndNameReferencesStopTheScan() throws {
        try writeJPEG("1.jpg")
        for corruptName in [false, true] {
            XCTAssertThrowsError(try MediaEnumerator.read(root, volume: .network) { fd, attrs, buffer, capacity in
                let count = getattrlistbulk(fd, &attrs, buffer, capacity, 0)
                if corruptName {
                    buffer.storeBytes(of: Int32.max, toByteOffset: 4 + MemoryLayout<attribute_set_t>.size, as: Int32.self)
                } else {
                    buffer.storeBytes(of: UInt32(capacity + 1), as: UInt32.self)
                }
                return count
            }) { XCTAssertEqual(($0 as NSError).code, Int(EIO)) }
        }
    }

    func testNonBulkSampleSkipsSidecarsAndNestedFoldersAndCanBeCancelled() throws {
        let folder = root.appendingPathComponent("album.jpg", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        for name in ["a.xmp", "b.txt", "c.MOV", ".hidden.jpg", "real.dng", "real.JPG", "album.jpg/child.jpg"] {
            try Data([1]).write(to: root.appendingPathComponent(name))
        }
        let unsupported: MediaEnumerator.BatchReader = { _, _, _, _ in errno = ENOTSUP; return -1 }
        let sample = try MediaEnumerator.read(root, volume: .network, sampleLimit: 2, readBatch: unsupported)
        XCTAssertEqual(Set(sample.map(\.name)), ["real.dng", "real.JPG"])
        let all = try MediaEnumerator.read(root, volume: .network, readBatch: unsupported)
        XCTAssertEqual(all.count, 6)
        XCTAssertEqual(all.filter(\.isDirectory).map(\.name), ["album.jpg"])
        var remainingChecks = 6
        XCTAssertThrowsError(try MediaEnumerator.read(root, volume: .network, shouldContinue: {
            remainingChecks -= 1
            return remainingChecks > 0
        }, readBatch: unsupported)) { XCTAssertTrue($0 is CancellationError) }
    }

    func testLocalFlagsPassCanBeCancelledAndNetworkUsesOnePass() throws {
        try writeJPEG("1.jpg")
        var flagsReads = 0
        let reader: MediaEnumerator.BatchReader = { fd, attrs, buffer, capacity in
            if attrs.commonattr & attrgroup_t(ATTR_CMN_FLAGS) != 0 { flagsReads += 1 }
            return getattrlistbulk(fd, &attrs, buffer, capacity, 0)
        }
        XCTAssertEqual(try MediaEnumerator.read(root, volume: .network, readBatch: reader).count, 1)
        XCTAssertEqual(flagsReads, 0)
        XCTAssertThrowsError(try MediaEnumerator.read(root, volume: .local,
            shouldContinue: { flagsReads == 0 }, readBatch: reader)) { XCTAssertTrue($0 is CancellationError) }
    }

    func testMediaKindClassification() {
        XCTAssertEqual(MediaKind(extension: "JPG"), .image)
        XCTAssertEqual(MediaKind(extension: "JpE"), .image)
        XCTAssertEqual(MediaKind(extension: "AVIFS"), .image)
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
        let rows: IndexSet = [3, 7, 200, 400, 90_002]
        XCTAssertEqual(PhotoLibrary.neighbors(index: 200, count: 100_000, direction: -1, ahead: 2, behind: 1,
                                              displayable: rows), [200, 7, 400, 3])
        XCTAssertEqual(PhotoLibrary.neighbors(index: 200, count: 100_000, direction: 1, ahead: 2, behind: 1,
                                              displayable: rows), [200, 400, 7, 90_002])
    }
}
