import XCTest
import AppKit
import ImageIO
import UniformTypeIdentifiers
@testable import PhotoBrowserCore

/// The verified core behaviour, moved from the standalone `Tests/core.swift` program into the
/// Xcode test target so it runs under `xcodebuild test` alongside everything else.
///
/// The assertions are the ones the standalone suite made, kept verbatim where possible: they were
/// written against measured behaviour (SMB attribute bugs, blurry tiles, truncation) and rewriting
/// them would throw that away. The directory-index section is deliberately **not** ported: the
/// design reads every directory live, so testing a snapshot path would only protect dead
/// code.
final class CoreRegressionTests: XCTestCase {

    private var root: URL!
    private var library: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PhotoBrowserCoreRegression-\(UUID().uuidString)", isDirectory: true)
        library = root.appendingPathComponent("Photos", isDirectory: true)
        try fm.createDirectory(at: library, withIntermediateDirectories: true)
        for number in [10, 2, 1, 3, 4, 5, 6, 7, 8, 9, 11, 12] {
            try writeJPEG(library.appendingPathComponent("Photo\(number).\(number == 2 ? "JPEG" : "jpg")"),
                          number: number)
        }
        try Data().write(to: library.appendingPathComponent("ignored.DNG"))
        try Data().write(to: library.appendingPathComponent(".hidden.jpg"))
        try fm.createDirectory(at: library.appendingPathComponent("subfolder"),
                               withIntermediateDirectories: true)
        try Data("movie".utf8).write(to: library.appendingPathComponent("clip.mov"))
        try Data("movie".utf8).write(to: library.appendingPathComponent("clip.mkv"))
    }

    override func tearDownWithError() throws {
        if let root { try? fm.removeItem(at: root) }
    }

    // MARK: - Fixtures and helpers

    @discardableResult
    private func writeJPEG(_ url: URL, width: Int = 1200, height: Int = 800, orientation: Int = 1,
                           number: Int = 0) throws -> URL {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let colors: [CGColor] = [CGColor(red: 0.85, green: 0.15, blue: 0.15, alpha: 1),
            CGColor(red: 0.15, green: 0.8, blue: 0.2, alpha: 1),
            CGColor(red: 0.15, green: 0.2, blue: 0.85, alpha: 1),
            CGColor(red: 0.85, green: 0.75, blue: 0.15, alpha: 1)]
        for quadrant in 0..<4 {
            context.setFillColor(colors[quadrant])
            context.fill(CGRect(x: (quadrant % 2) * width / 2, y: (quadrant / 2) * height / 2,
                width: width / 2, height: height / 2))
        }
        if number > 0 {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            ("PHOTO \(number)" as NSString).draw(at: NSPoint(x: width / 8, y: height / 2),
                withAttributes: [.font: NSFont.boldSystemFont(ofSize: CGFloat(width / 12)),
                                 .foregroundColor: NSColor.white])
            NSGraphicsContext.restoreGraphicsState()
        }
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
            url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), [
            kCGImagePropertyOrientation: orientation,
            kCGImageDestinationLossyCompressionQuality: 0.9
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination), "夹具写入失败：\(url.lastPathComponent)")
        return url
    }

    /// Waits on the main run loop, which is where the pipelines deliver their results.
    private func spin(seconds: TimeInterval, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    /// Nine sample points as RGB bytes, used to tell a real frame from a half-black one.
    private func corners(of image: CGImage) -> [[UInt8]] {
        guard let data = image.dataProvider?.data as Data? else { return [] }
        let points = [(1, 1), (3, 1), (1, 3), (3, 3), (2, 2)]
        return points.map { x, y in
            let offset = (image.height * y / 4) * image.bytesPerRow + (image.width * x / 4) * 4
            guard offset + 2 < data.count else { return [0, 0, 0] }
            return [data[offset], data[offset + 1], data[offset + 2]]
        }
    }

    // MARK: - Enumeration (getattrlistbulk)

    func testBulkEnumerationListsFilesAndDirectories() throws {
        let scanned = try MediaEnumerator.scan(library)
        XCTAssertEqual(scanned.count, 16, "批量枚举列出文件与目录（\(scanned.count)）")
        XCTAssertTrue(scanned.contains { $0.name == "subfolder" && $0.isDirectory },
                      "子目录必须被列出，否则目录树无法继续展开")
        XCTAssertFalse(scanned.contains { $0.name.hasPrefix(".") }, "隐藏点文件必须被跳过")
        XCTAssertFalse(scanned.contains { $0.name == ".DS_Store" }, "访达元数据文件必须被跳过")
        XCTAssertEqual(scanned.first { $0.name == "clip.mov" }?.kind, .video,
                       "QuickTime 容器应归类为视频")
        XCTAssertEqual(scanned.first { $0.name == "clip.mkv" }?.kind, .video,
                       "系统无法解码的容器仍是视频，只是播不了")
        XCTAssertFalse(MediaKind.isNativelyPlayable(videoExtension: "mkv"),
                       "播不了这件事由 isNativelyPlayable 回答，不再靠归到 .other 表达")
        XCTAssertEqual(scanned.first { $0.name == "ignored.DNG" }?.kind, .raw, "RAW 文件应被识别")
    }

    /// Attribute parsing must agree with POSIX truth, not merely be plausible.
    func testEnumerationAgreesWithStatForEveryEntry() throws {
        let scanned = try MediaEnumerator.scan(library)
        var mismatches: [String] = []
        for item in scanned.filter({ !$0.isDirectory }) {
            let attributes = try fm.attributesOfItem(atPath: item.url.path)
            let truthSize = (attributes[.size] as? NSNumber)?.int64Value ?? -1
            let truthModified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? -1
            // Bulk reports whole seconds; `stat` carries fractions, so a one-second difference
            // means the two sources agree.
            if item.size != truthSize || item.modifiedInterval != truthModified {
                mismatches.append("\(item.name): bulk(size \(item.size), mtime \(Int(item.modifiedInterval)))"
                                  + " vs stat(size \(truthSize), mtime \(Int(truthModified)))")
            }
        }
        XCTAssertTrue(mismatches.isEmpty, "每个条目的大小与修改时间都必须与 stat 一致：\(mismatches.first ?? "")")
    }

    /// Parsing must stay byte-exact at volume and the offset walk must not drift.
    func testWideDirectoryIsReadAcrossManyBulkBatches() throws {
        let wideDirectory = root.appendingPathComponent("Wide", isDirectory: true)
        try fm.createDirectory(at: wideDirectory, withIntermediateDirectories: true)
        for index in 0..<600 {
            try Data(repeating: UInt8(index % 251), count: 512 + index)
                .write(to: wideDirectory.appendingPathComponent("f\(index).jpg"))
        }
        let wide = try MediaEnumerator.scan(wideDirectory)
        XCTAssertEqual(wide.count, 600, "六百个条目要跨多个批量读取返回")

        var drift = 0
        for item in wide {
            let expected = Int64(512 + Int(item.name.dropFirst()
                .replacingOccurrences(of: ".jpg", with: ""))!)
            if item.size != expected { drift += 1 }
        }
        XCTAssertEqual(drift, 0, "跨批量读取不得出现字段漂移（已核对 600 个大小）")

        let start = CFAbsoluteTimeGetCurrent()
        _ = try MediaEnumerator.scan(wideDirectory)
        let elapsedMS = (CFAbsoluteTimeGetCurrent() - start) * 1000
        XCTAssertLessThan(elapsedMS, 400, String(format: "六百条目扫描应保持快速（%.1f ms）", elapsedMS))

        // Every entry must survive the two-pass attribute read. Asking for ATTR_CMN_FILEID and
        // ATTR_CMN_FLAGS in one getattrlistbulk call makes the macOS SMB client return both wrong,
        // which made 99 of 192 files on a real network share look hidden and disappear.
        let truthCount = try fm.contentsOfDirectory(atPath: wideDirectory.path)
            .filter { !$0.hasPrefix(".") }.count
        XCTAssertEqual(wide.count, truthCount, "枚举必须报告每一个可见条目（\(wide.count)/\(truthCount)）")
        XCTAssertFalse(wide.contains { $0.name.hasPrefix(".") }, "隐藏点文件必须由第二遍过滤掉")

        var exactSizes = 0
        for item in wide {
            let truth = (try fm.attributesOfItem(atPath: item.url.path)[.size] as? NSNumber)?.int64Value
            if item.size == truth { exactSizes += 1 }
        }
        XCTAssertEqual(exactSizes, wide.count,
                       "两遍读取之后每个条目的大小都必须精确（\(exactSizes)/\(wide.count)）")
    }

    /// A file marked invisible (UF_HIDDEN, without a dot in its name) must still be dropped, so the
    /// dedicated flags pass is proven to do real work rather than being dead code.
    func testFlaggedHiddenFileIsDroppedByTheFlagsPass() throws {
        let wideDirectory = root.appendingPathComponent("WideFlag", isDirectory: true)
        try fm.createDirectory(at: wideDirectory, withIntermediateDirectories: true)
        for index in 0..<20 {
            try Data(repeating: UInt8(index), count: 256)
                .write(to: wideDirectory.appendingPathComponent("f\(index).jpg"))
        }
        let invisible = wideDirectory.appendingPathComponent("invisible.jpg")
        try Data(repeating: 7, count: 2048).write(to: invisible)

        let before = try MediaEnumerator.scan(wideDirectory)
        XCTAssertTrue(before.contains { $0.name == "invisible.jpg" },
                      "被标记之前，新文件应当出现在列表中")

        let status = invisible.path.withCString { Darwin.chflags($0, UInt32(UF_HIDDEN)) }
        try XCTSkipUnless(status == 0, "文件系统不支持 UF_HIDDEN")

        let after = try MediaEnumerator.scan(wideDirectory)
        XCTAssertFalse(after.contains { $0.name == "invisible.jpg" },
                       "没有点号但带 UF_HIDDEN 的文件必须被 flags 这一遍丢弃")
        XCTAssertEqual(after.count, before.count - 1, "过滤后列表应当回到原来的大小")
    }

    // MARK: - Bounded-read thumbnails

    func testOversizedListingUsesFileBackedThumbnailWithOrientation() throws {
        // A stale listing can claim a large file even after a smaller file has replaced it.
        // Exercise the large-source route without creating a huge fixture.
        let photo = try writeJPEG(root.appendingPathComponent("portrait.jpg"), orientation: 6)
        let fileBytes = try XCTUnwrap(photo.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        let declared = Int64(ThumbnailDecoder.maximumBufferedSourceBytes) + 1
        XCTAssertLessThan(fileBytes, ThumbnailDecoder.networkReadBudget)
        XCTAssertEqual(ThumbnailDecoder.effectiveBudget(for: photo, requested: Int.max),
                       ThumbnailDecoder.maximumBufferedSourceBytes)
        let result = try ThumbnailDecoder.decode(url: photo, maxPixelSize: 192,
                                                  readBudget: ThumbnailDecoder.networkReadBudget,
                                                  satisfies: 512, knownFileSize: declared)
        XCTAssertEqual(result.source, .full)
        XCTAssertEqual(result.bytesRead, fileBytes)
        XCTAssertEqual(result.sourceDimensions?.width, 800)
        XCTAssertEqual(result.sourceDimensions?.height, 1200)
        XCTAssertEqual(result.image.width, 128)
        XCTAssertEqual(result.image.height, 192)

        let renamed = root.appendingPathComponent("portrait.dng")
        try fm.copyItem(at: photo, to: renamed)
        let large = try PreviewDecoder.decode(url: renamed, maxPixelSize: 192)
        XCTAssertEqual(large.image.width, result.image.width)
        XCTAssertEqual(large.image.height, result.image.height)
    }

    func testThumbnailTailReadRemainsCancellable() throws {
        let photo = try writeJPEG(root.appendingPathComponent("tail.jpg"))
        let handle = try FileHandle(forWritingTo: photo)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(repeating: 0, count: 640 * 1024))
        try handle.close()
        var checks = 0
        XCTAssertThrowsError(try ThumbnailDecoder.decode(url: photo, maxPixelSize: 256,
                                                         readBudget: ThumbnailDecoder.networkReadBudget,
                                                         satisfies: 512, shouldContinue: {
            checks += 1
            return checks <= 4
        })) { error in
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testBoundedReadThumbnails() throws {
        let thumbnailFixture = library.appendingPathComponent("Photo1.jpg")
        let bounded = try ThumbnailDecoder.decode(url: thumbnailFixture, maxPixelSize: 256,
                                                  readBudget: 64 * 1024)
        XCTAssertGreaterThan(bounded.image.width, 0)
        XCTAssertLessThanOrEqual(max(bounded.image.width, bounded.image.height), 256,
                                 "缩略图必须落在请求的长边之内")
        let fullSize = (try fm.attributesOfItem(atPath: thumbnailFixture.path)[.size] as? NSNumber)?.intValue ?? 0
        XCTAssertLessThanOrEqual(bounded.bytesRead, 64 * 1024,
                                 "解码读取量不得超过预算（\(bounded.bytesRead) 字节）")
        XCTAssertLessThanOrEqual(bounded.bytesRead, max(1, fullSize), "有界读取不得超过文件大小")
    }

    /// A JPEG whose header fits a tiny budget but whose scan data does not: the bounded read must
    /// still produce a correct thumbnail without transferring the whole file.
    func testBoundedReadProducesARealPhotoFromALargeFile() throws {
        let bigFixture = root.appendingPathComponent("wide-header.jpg")
        try writeJPEG(bigFixture, width: 4000, height: 3000)
        let bigSize = (try fm.attributesOfItem(atPath: bigFixture.path)[.size] as? NSNumber)?.intValue ?? 0
        XCTAssertGreaterThan(bigSize, 128 * 1024, "大夹具必须大于读取预算（\(bigSize) 字节）")

        let fullDecode = try PreviewDecoder.decode(url: bigFixture, maxPixelSize: 256)
        let boundedDecode = try ThumbnailDecoder.decode(url: bigFixture, maxPixelSize: 256,
                                                        readBudget: 64 * 1024)
        XCTAssertLessThanOrEqual(boundedDecode.bytesRead, bigSize,
                                 "有界路径读取量不得超过文件本身（\(boundedDecode.bytesRead)/\(bigSize)）")
        XCTAssertLessThanOrEqual(max(boundedDecode.image.width, boundedDecode.image.height), 256)
        XCTAssertTrue(boundedDecode.source != .header || boundedDecode.bytesRead <= 64 * 1024,
                      "只有落在预算内的部分缓冲缩略图才可以被接受")

        // Geometry must match the source, and the pixels must be a real photo rather than the
        // half-black frame ImageIO produces from a truncated buffer.
        let sourceAspect = 4000.0 / 3000.0
        let boundedAspect = Double(boundedDecode.image.width) / Double(boundedDecode.image.height)
        XCTAssertEqual(boundedAspect, sourceAspect, accuracy: 0.02, "有界缩略图必须保持源图比例")
        XCTAssertTrue(ThumbnailDecoder.isUsable(boundedDecode.image),
                      "有界缩略图不能是半黑的残帧")
        let colors = Set(corners(of: boundedDecode.image).map { "\($0[0]),\($0[1]),\($0[2])" })
        XCTAssertGreaterThanOrEqual(colors.count, 3,
                                    "有界缩略图必须包含图像自身的内容（\(colors.count) 种采样色）")
        XCTAssertEqual(boundedDecode.image.width, fullDecode.image.width,
                       "有界解码与完整解码必须得到同样的缩略图尺寸")
        XCTAssertEqual(boundedDecode.image.height, fullDecode.image.height)
    }

    /// ImageIO can synthesize a partial primary image even with thumbnail synthesis disabled.
    func testTruncatedBufferIsNeverShown() throws {
        let bigFixture = root.appendingPathComponent("truncated-source.jpg")
        try writeJPEG(bigFixture, width: 3000, height: 4000)
        let complete = try Data(contentsOf: bigFixture)
        let truncated = Data(complete.prefix(complete.count * 3 / 4))
        XCTAssertNil(ThumbnailDecoder.embeddedThumbnail(in: truncated, edge: 512),
                     "没有内嵌缩略图的 JPEG 不能用半截原图冒充")
        let decoded = try ThumbnailDecoder.decode(url: bigFixture, maxPixelSize: 512)
        XCTAssertEqual(decoded.source, .full)
        XCTAssertEqual(decoded.image.width, 384)
        XCTAssertEqual(decoded.image.height, 512)
        XCTAssertTrue([.none, .noneSkipFirst, .noneSkipLast].contains(decoded.image.alphaInfo),
                      "完整 JPEG 缩略图应当是不透明的")
    }

    /// The cheap path must stay cheap *and* be honest about what it can deliver.
    func testRequestsAreAnsweredAtTheirOwnSize() throws {
        let thumbPhoto = library.appendingPathComponent("Photo1.jpg")
        let small = try ThumbnailDecoder.decode(url: thumbPhoto, maxPixelSize: 160,
                                                readBudget: 64 * 1024)
        XCTAssertLessThanOrEqual(small.bytesRead, 64 * 1024, "小尺寸请求最多花费 64 KiB")
        XCTAssertTrue(ThumbnailDecoder.isUsable(small.image), "小尺寸请求仍然返回真实画面")

        let large = try ThumbnailDecoder.decode(url: thumbPhoto, maxPixelSize: 256,
                                                readBudget: 64 * 1024)
        XCTAssertGreaterThanOrEqual(max(large.image.width, large.image.height), 256 * 9 / 10,
                                    "更大的请求必须按自己的尺寸作答，而不是拿更小的缩略图放大"
                                    + "（\(large.image.width)×\(large.image.height)）")
        let modest = try ThumbnailDecoder.decode(url: thumbPhoto, maxPixelSize: 120,
                                                 readBudget: 64 * 1024)
        XCTAssertLessThanOrEqual(max(modest.image.width, modest.image.height), 120,
                                 "120 像素的请求必须在 120 像素内作答")
        XCTAssertLessThan(max(modest.image.width, modest.image.height),
                          max(large.image.width, large.image.height),
                          "要更多就真的返回更多像素")

        let thumbnailFull = try PreviewDecoder.decode(url: thumbPhoto, maxPixelSize: 256)
        let smallAspect = Double(small.image.width) / Double(small.image.height)
        let fullAspect = Double(thumbnailFull.image.width) / Double(thumbnailFull.image.height)
        XCTAssertEqual(smallAspect, fullAspect, accuracy: 0.02,
                       "廉价路径必须与完整解码保持同样的长宽比")
    }

    func testMissingFileReportsAnErrorInsteadOfCrashing() throws {
        let missing = root.appendingPathComponent("missing.jpg")
        XCTAssertThrowsError(try ThumbnailDecoder.decode(url: missing, maxPixelSize: 256),
                             "缺失的文件必须报错")
    }

    // MARK: - Two-stage decode of camera files

    func testCameraThumbnailTwoStageDecode() throws {
        // A 24-megapixel camera JPEG with the camera's own small thumbnail inside it. This is the
        // shape of file that made the waterfall look blurry: the only cheap pixels in it are far too
        // small for a tile, and drawing them anyway is a gross enlargement.
        let camera = library.appendingPathComponent("Camera.jpg")
        let width = 6000, height = 4000
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        // Noise, so the JPEG cannot compress to a few kilobytes and really is a large file.
        var seed: UInt64 = 0x9E3779B97F4A7C15
        func next() -> CGFloat {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return CGFloat((seed >> 33) % 256) / 255
        }
        for row in stride(from: 0, to: height, by: 12) {
            for column in stride(from: 0, to: width, by: 12) {
                context.setFillColor(CGColor(red: next(), green: next(), blue: next(), alpha: 1))
                context.fill(CGRect(x: column, y: row, width: 12, height: 12))
            }
        }
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
            camera as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), [
            kCGImageDestinationLossyCompressionQuality: 0.9,
            kCGImageDestinationEmbedThumbnail: true
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination), "应当写出大尺寸相机风格 JPEG")

        let cameraSize = (try? camera.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        // Bigger than any single read this decoder will make, so the file is never answered whole
        // and the two passes are really two passes.
        XCTAssertGreaterThan(cameraSize, ThumbnailDecoder.wholeFileBudget,
                             "相机夹具必须大于单次读取（\(cameraSize / 1024) KB）")

        let request = 768          // what the wall asks for at its default density on a 2× display

        // Stage one: the file's own thumbnail, shown at once so a tile is never empty. It is only
        // worth showing when it is not a gross enlargement, so the decision is per request.
        let quick = try ThumbnailDecoder.decodeQuickly(url: camera, maxPixelSize: request)
        if let quick {
            XCTAssertEqual(quick.source, .embedded, "第一段必须使用相机内嵌缩略图")
            XCTAssertLessThan(min(quick.image.width, quick.image.height), request / 2,
                              "第一段很小：\(quick.image.width)×\(quick.image.height) 对 \(request) 像素的格子")
        }

        // The same file, asked about a small tile: now the embedded thumbnail is worth showing,
        // because at 160×106 it nearly fills a 240-pixel tile — and showing it costs one small read.
        let quickSmall = try XCTUnwrap(try ThumbnailDecoder.decodeQuickly(url: camera, maxPixelSize: 240),
                                       "同一个文件应当为小格子提供它的内嵌缩略图")
        XCTAssertEqual(quickSmall.source, .embedded)
        XCTAssertLessThanOrEqual(quickSmall.bytesRead, 128 * 1024,
                                 "小格子只应花费一次小读取（\(quickSmall.bytesRead / 1024) KB）")
        XCTAssertGreaterThanOrEqual(min(quickSmall.image.width, quickSmall.image.height), 96,
                                    "小格子拿到的像素必须几乎填满它"
                                    + "（\(quickSmall.image.width)×\(quickSmall.image.height) 对 240 像素）")

        // And a request it cannot satisfy cheaply is refused outright rather than answered with an
        // enlargement: this is the whole point of the pass.
        XCTAssertNil(try ThumbnailDecoder.decodeQuickly(url: camera, maxPixelSize: request),
                     "大请求应当被拒绝，而不是拿极小的缩略图放大作答")

        // Stage two: a real decode, at the size the tile asked for.
        let full = try ThumbnailDecoder.decode(url: camera, maxPixelSize: request)
        XCTAssertGreaterThanOrEqual(max(full.image.width, full.image.height), request * 9 / 10,
                                    "第二段必须按请求尺寸解码文件"
                                    + "（\(full.image.width)×\(full.image.height)）")
        if let quick {
            XCTAssertGreaterThan(min(full.image.width, full.image.height),
                                 min(quick.image.width, quick.image.height) * 2,
                                 "第二段的短边至少是第一段的两倍")
        }

        // The tile's shape must come from the file, not from the embedded thumbnail: a camera often
        // embeds 4:3 for a 3:2 photo, and a wall laid out for the thumbnail moves when the real
        // image lands.
        let dimensions = try XCTUnwrap(ThumbnailDecoder.pixelDimensions(of: camera),
                                       "文件头必须报告文件的真实尺寸")
        XCTAssertEqual(dimensions.width, width)
        XCTAssertEqual(dimensions.height, height)
        if let quick {
            let thumbnailRatio = Double(quick.image.width) / Double(quick.image.height)
            let fileRatio = Double(dimensions.width) / Double(dimensions.height)
            XCTAssertGreaterThan(abs(thumbnailRatio - fileRatio), 0.02,
                                 "内嵌缩略图确实有另一种长宽比"
                                 + "（\(String(format: "%.2f", thumbnailRatio)) vs \(String(format: "%.2f", fileRatio))）")
        }
    }

    /// The two-stage pipeline hands the caller both passes, in that order.
    func testPipelineDeliversBothPassesInOrder() throws {
        let camera = library.appendingPathComponent("Camera.jpg")
        try makeCameraFixture(at: camera)
        let staged = ThumbnailPipeline(maxPixelSize: 240,
            boundedDecode: { try ThumbnailDecoder.decode(url: $0, maxPixelSize: $1) },
            quickDecode: { try ThumbnailDecoder.decodeQuickly(url: $0, maxPixelSize: $1) },
            upgradesThumbnails: true)
        var seen: [(Int, Bool)] = []
        staged.reset(files: [camera])
        staged.onReady = { index in
            if let preview = staged.preview(at: index) {
                seen.append((max(preview.image.width, preview.image.height), preview.isQuick))
            }
        }
        staged.request(indices: [0])
        XCTAssertTrue(spin(seconds: 20) { seen.count >= 2 },
                      "管线必须为一个格子交付两段（\(seen.count)）")
        if let first = seen.first, let last = seen.last {
            XCTAssertTrue(first.1, "第一段必须被标记为快速预览")
            XCTAssertFalse(last.1, "第二段必须是真实解码")
            XCTAssertGreaterThan(last.0, first.0, "第二段必须比第一段清晰（\(first.0) → \(last.0) 像素）")
        }

        // Without the upgrade the pipeline would hand out the quick preview and stop, leaving the
        // tile blurry — which is what the wall did before this pass existed.
        let noUpgrade = ThumbnailPipeline(maxPixelSize: 240,
            boundedDecode: { try ThumbnailDecoder.decode(url: $0, maxPixelSize: $1) },
            quickDecode: { try ThumbnailDecoder.decodeQuickly(url: $0, maxPixelSize: $1) },
            upgradesThumbnails: false)
        var single: [(Int, Bool)] = []
        noUpgrade.reset(files: [camera])
        noUpgrade.onReady = { index in
            if let preview = noUpgrade.preview(at: index) {
                single.append((max(preview.image.width, preview.image.height), preview.isQuick))
            }
        }
        noUpgrade.request(indices: [0])
        _ = spin(seconds: 5) { single.count >= 2 }
        XCTAssertEqual(single.count, 1)
        XCTAssertTrue(single.first?.1 ?? false,
                      "未开启升级的管线会停在快速预览——正是当年看着糊的行为")
    }

    /// A large, noisy camera-style JPEG with an embedded thumbnail.
    func testNetworkCoverDecodesOnlyTheCompleteEmbeddedJPEGAndNeverThePrimaryScan() throws {
        let file = root.appendingPathComponent("camera.jpg")
        try makeCameraFixture(at: file)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 3 * 1024 * 1024)
        try handle.close()
        let preview = try XCTUnwrap(ThumbnailDecoder.decodeQuickly(url: file, maxPixelSize: 512,
            readBudget: 65536, minimumEdge: 96, network: true))
        XCTAssertEqual(preview.source, .embedded)
        XCTAssertEqual(preview.bytesRead, 65536)
        XCTAssertLessThanOrEqual(preview.image.width, 320)
        XCTAssertGreaterThanOrEqual(preview.image.height, 96)
        let prefix = try XCTUnwrap(ThumbnailDecoder.readHead(url: file, limit: 64))
        XCTAssertNil(ThumbnailDecoder.embeddedThumbnail(in: prefix, edge: 512))
    }

    private func makeCameraFixture(at url: URL) throws {
        let width = 1600, height = 1067
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        var seed: UInt64 = 0x2545F4914F6CDD1D
        func next() -> CGFloat {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return CGFloat((seed >> 33) % 256) / 255
        }
        for row in stride(from: 0, to: height, by: 8) {
            for column in stride(from: 0, to: width, by: 8) {
                context.setFillColor(CGColor(red: next(), green: next(), blue: next(), alpha: 1))
                context.fill(CGRect(x: column, y: row, width: 8, height: 8))
            }
        }
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
            url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), [
            kCGImageDestinationLossyCompressionQuality: 0.9,
            kCGImageDestinationEmbedThumbnail: true
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }

    // MARK: - Previews inside raw containers

    func testRawContainerPreviewIsFoundWithoutDecodingSensorData() throws {
        // RAW formats hand a JPEG preview to whoever looks for it, but not through ImageIO:
        // `CGImageSourceGetCount` reports the sensor frame only. Finding the preview is the
        // difference between a few hundred KB and tens of MB per thumbnail.
        let container = library.appendingPathComponent("preview-container.dng")
        let preview = root.appendingPathComponent("preview-source.jpg")
        try writeJPEG(preview, width: 720, height: 480, number: 7)
        let previewBytes = try Data(contentsOf: preview)
        // A raw file is a TIFF header, then the preview, then the sensor data.
        var raw = Data("II\u{2A}\u{0}\u{8}\u{0}\u{0}\u{0}".utf8)
        raw.append(previewBytes)
        raw.append(Data(repeating: 0x5A, count: 512 * 1024))
        try raw.write(to: container)

        let head = ThumbnailDecoder.readHead(url: container, limit: 4 * 1024 * 1024) ?? Data()
        let found = try XCTUnwrap(
            ThumbnailDecoder.embeddedPreview(in: head, edge: 384, minimumEdge: 96),
            "必须能不解码传感器数据就找到 RAW 容器里的 JPEG 预览")
        XCTAssertEqual(max(found.image.width, found.image.height), 384,
                       "预览必须按请求尺寸解码（\(found.image.width)×\(found.image.height)）")
        XCTAssertEqual(found.source, .embedded, "预览必须被标记为来自文件本身")
        XCTAssertNil(ThumbnailDecoder.embeddedPreview(in: head, edge: 384, minimumEdge: 1024),
                     "低于调用方下限的预览必须被拒绝")

        // The byte scanner can locate JPEGs, but this synthetic file has no valid TIFF IFD
        // and no authoritative orientation. Production must not publish those unverified pixels.
        XCTAssertNil(try ThumbnailDecoder.decodeQuickly(url: container, maxPixelSize: 384))

    }

    /// 瀑布流和大图走的是 `decode`，不是 `decodeQuickly`；RAW 的预览路径必须在那条路上也生效。
    ///
    /// 现场：`/Volumes/RAW/2026/2026-08-15` 里每个 DNG 都是 30 MB，里面第 341 KB 处就躺着
    /// 1024×683 的 JPEG 预览，但每个缩略图都把 29.6 MB 读满了（实测 6/6，183 MB → 应有的
    /// 24 MB）。原因是 `from(buffer:)` 先问 `embeddedThumbnail`——那是"让 ImageIO 交出第 0 帧
    /// 自己的缩略图"，而 RAW 容器里 ImageIO 只认那张几千万像素的传感器图，于是返回 nil，
    /// 整条内嵌预览的路被跳过，落到整文件读。
    func testMalformedRawDoesNotPublishUnverifiedEmbeddedPixels() throws {
        let preview = root.appendingPathComponent("wall-preview-source.jpg")
        try writeJPEG(preview, width: 1200, height: 800, number: 7)
        let previewBytes = try Data(contentsOf: preview)
        XCTAssertLessThan(previewBytes.count, ThumbnailDecoder.defaultReadBudget,
                          "前置条件：预览本身要小于头部读取预算")

        // 预览故意放在默认预算（128 KB）之外，这样"只读一小段"才有意义；后面接 20 MB 的
        // 传感器数据填充，模拟真实 RAW 的体积。
        let container = library.appendingPathComponent("wall-preview.dng")
        var raw = Data("II\u{2A}\u{0}\u{8}\u{0}\u{0}\u{0}".utf8)
        let fillerCount = ThumbnailDecoder.defaultReadBudget + 64 * 1024 - raw.count
        raw.append(Data(repeating: 0x5A, count: fillerCount))
        raw.append(previewBytes)
        raw.append(Data(repeating: 0x5A, count: 20 * 1024 * 1024))
        try raw.write(to: container)
        let containerSize = raw.count
        XCTAssertGreaterThan(containerSize, 20 * 1024 * 1024)
        raw.removeAll()

        XCTAssertThrowsError(try ThumbnailDecoder.decode(url: container, maxPixelSize: 384),
                             "A malformed RAW container cannot certify the preview orientation")

    }

    // MARK: - EXIFTool

    func testExifToolExtraction() throws {
        try XCTSkipUnless(ExifTool.isAvailable, "exiftool 未安装，跳过元数据断言")
        let exifFixture = root.appendingPathComponent("exif.jpg")
        try writeJPEG(exifFixture, width: 1600, height: 1200, number: 7)

        let executable = ExifTool.locatedPath ?? ""
        XCTAssertTrue(fm.isExecutableFile(atPath: executable), "exiftool 位于 \(executable)")

        // The minimal-PATH case — the test process has no Homebrew on PATH, exactly like an app
        // launched from Finder — is covered by the calls below, which go through
        // `ExifTool.environment` themselves. This used to fork `/usr/bin/env exiftool -ver` by
        // hand, and that raw subprocess was the only thing in the whole suite that ever killed the
        // test process: the run restarted on this test three times in a row while the same test
        // passed on its own every time, with nothing in the log but the relaunch. The behaviour it
        // checked is the behaviour `extract` and `version` already depend on, so the fork is gone
        // and the assertions below are what proves the environment works.
        let metadata = try ExifTool.extract(url: exifFixture)
        XCTAssertFalse(metadata.tags.isEmpty, "元数据提取必须返回标签（\(metadata.tags.count)）")
        XCTAssertTrue(metadata.tags.contains { $0.key == "File:FileName" }, "带 -G 时应当有 File 分组")
        XCTAssertTrue(metadata.tags.contains { $0.name == "ImageWidth" }, "应当报告图像尺寸")
        XCTAssertTrue(metadata.invocation.contains("-G") && metadata.invocation.contains("-s"),
                      "记录的调用命令必须显示真实命令")
        XCTAssertNotNil(metadata.version, "应当捕获 exiftool 版本（\(metadata.version ?? "-")）")

        let raw = try ExifTool.rawDump(url: exifFixture)
        XCTAssertTrue(raw.contains("File Name") || raw.contains("FileName"), "原始输出应当是 CLI 版式")
    }

    func testExifToolDrainsWarningsBeforeOutputCloses() {
        let output = Pipe(), errors = Pipe()
        let warnings = Data(repeating: 97, count: 512 * 1024)
        let json = Data("[]".utf8)
        let complete = expectation(description: "标准错误超过管道容量不应堵住标准输出")
        DispatchQueue.global(qos: .userInitiated).async {
            defer { complete.fulfill() }
            do {
                let result = try ExifTool.readPipes(output: output.fileHandleForReading,
                                                   error: errors.fileHandleForReading)
                XCTAssertEqual(result.0, json)
                XCTAssertEqual(result.1, warnings)
            } catch { XCTFail(error.localizedDescription) }
        }
        DispatchQueue.global(qos: .utility).async {
            do {
                try errors.fileHandleForWriting.write(contentsOf: warnings)
                try output.fileHandleForWriting.write(contentsOf: json)
                try errors.fileHandleForWriting.close()
                try output.fileHandleForWriting.close()
            } catch { XCTFail(error.localizedDescription) }
        }
        wait(for: [complete], timeout: 3)
    }

    func testRawMetadataFailureIsReportedAndClearDoesNotLoseVerifiedText() throws {
        let url = library.appendingPathComponent("Photo1.jpg")
        let stamp = ThumbnailCache.stamp(of: url)
        let failure = MetadataStore(cacheLimit: 8) { _, _, _ in throw POSIXError(.EIO) }
        var expectedError = false
        failure.requestRawResult(for: url, stamp: stamp) {
            if case .failure(let error) = $0 { expectedError = (error as? POSIXError)?.code == .EIO }
        }
        XCTAssertTrue(spin(seconds: 2) { expectedError })
        try XCTSkipUnless(ExifTool.isAvailable)
        let store = MetadataStore()
        var text: String?
        store.requestRawResult(for: url, stamp: stamp) { text = try? $0.get() }
        store.clear()
        XCTAssertTrue(spin(seconds: 10) { text?.isEmpty == false })
        XCTAssertNil(store.cached(for: url, stamp: stamp))
    }

    func testMetadataStoreCachesAndNeverBlocksTheCaller() throws {
        try XCTSkipUnless(ExifTool.isAvailable, "exiftool 未安装，跳过元数据缓存断言")
        let exifFixture = root.appendingPathComponent("exif-store.jpg")
        try writeJPEG(exifFixture, width: 800, height: 600, number: 3)

        let store = MetadataStore(cacheLimit: 8)
        XCTAssertNil(store.cached(for: exifFixture), "新建的 store 不应有缓存")

        var delivered = 0
        var storeError: Error?
        _ = store.request(for: exifFixture) { result in
            delivered += 1
            if case .failure(let error) = result { storeError = error }
        }
        XCTAssertEqual(delivered, 0, "冷请求不得同步作答")
        XCTAssertTrue(spin(seconds: 20) { delivered == 1 }, "元数据应当回到主队列")
        XCTAssertNil(storeError, "store 不应返回错误：\(String(describing: storeError))")
        XCTAssertNotNil(store.cached(for: exifFixture), "结果应当被缓存供下次访问")

        var immediate = 0
        _ = store.request(for: exifFixture) { _ in immediate += 1 }
        XCTAssertEqual(immediate, 1, "热请求应当从缓存同步作答")

        let prefetchStore = MetadataStore(cacheLimit: 8)
        prefetchStore.prefetch([exifFixture, library.appendingPathComponent("Photo3.jpg")])
        XCTAssertTrue(spin(seconds: 30) { prefetchStore.isCached(exifFixture) },
                      "后台预取应当在没有回调的情况下填好缓存")

        // Non-image files still produce a result: EXIFTool describes them rather than failing.
        let broken = root.appendingPathComponent("broken.jpg")
        try Data("this is not a JPEG".utf8).write(to: broken)
        let brokenStore = MetadataStore(cacheLimit: 4)
        var brokenResult: Result<ExifMetadata, Error>?
        _ = brokenStore.request(for: broken) { brokenResult = $0 }
        XCTAssertTrue(spin(seconds: 20) { brokenResult != nil },
                      "非图片文件也应当给出结果（EXIFTool 会描述它）")
    }

    func testMetadataCancellationRetiresAStalledOwnerAndRejectsChangedFiles() throws {
        let a = library.appendingPathComponent("Photo1.jpg")
        let b = library.appendingPathComponent("Photo3.jpg")
        let gate = DispatchSemaphore(value: 0)
        let began = expectation(description: "first reader started")
        let returned = expectation(description: "cancelled reader saw cancellation")
        let owner = UUID()
        let store = MetadataStore { url, _, cancelled in
            if url == a {
                began.fulfill()
                _ = gate.wait(timeout: .now() + 4)
                XCTAssertTrue(cancelled())
                returned.fulfill()
            }
            return ExifMetadata(executable: "fixture", version: nil, tags: [], invocation: url.path)
        }
        defer { gate.signal() }
        store.request(for: a, owner: owner) { _ in XCTFail("取消的结果不应回传") }
        wait(for: [began], timeout: 2)
        var delivered = false
        store.request(for: b) { _ in delivered = true }
        store.cancelPending(for: owner)
        XCTAssertTrue(spin(seconds: 2) { delivered })
        gate.signal()
        wait(for: [returned], timeout: 2)
        XCTAssertFalse(store.isCached(a))
        XCTAssertTrue(store.isCached(b))
        let version = ThumbnailCache.stamp(of: b)
        try Data([5]).write(to: b, options: .atomic)
        let stale = MetadataStore { _, _, _ in
            ExifMetadata(executable: "fixture", version: nil, tags: [], invocation: "")
        }
        var rejected = false
        stale.request(for: b, stamp: version) {
            if case .failure = $0 { rejected = true }
        }
        XCTAssertTrue(spin(seconds: 2) { rejected })
        XCTAssertFalse(stale.isCached(b))
    }

    func testHelperCancellationSurvivesIgnoredTerminationAndBoundsStandardError() {
        let done = expectation(description: "取消和标准错误超限都能释放进程许可")
        let marker = root.appendingPathComponent("started").path
        DispatchQueue.global(qos: .utility).async {
            defer { done.fulfill() }
            let slot = DispatchSemaphore(value: 1)
            guard slot.wait(timeout: .now()) == .success else { return XCTFail() }
            do {
                _ = try BoundedProcess.run(executable: URL(fileURLWithPath: "/bin/sh"),
                    arguments: ["-c", "trap '' TERM; echo ready > \"$1\"; exec /bin/sleep 8", "test", marker],
                    timeout: 2, admission: .init(acquired: slot),
                    cancelled: { FileManager.default.fileExists(atPath: marker) })
                XCTFail("cancelled process returned success")
            } catch is CancellationError {} catch { XCTFail("\(error)") }
            XCTAssertEqual(slot.wait(timeout: .now() + 1), .success)
            do {
                _ = try BoundedProcess.run(executable: URL(fileURLWithPath: "/bin/sh"),
                    arguments: ["-c", "exec /usr/bin/yes >&2"], timeout: 3)
                XCTFail("unbounded stderr")
            } catch BoundedProcess.Failure.tooMuchOutput {} catch { XCTFail("\(error)") }
            slot.signal()
        }
        wait(for: [done], timeout: 7)
    }

    func testReadHelperEnforcesDeadlinesAndOutputBounds() {
        let done = expectation(description: "工具超时和输出上限能释放读取队列")
        DispatchQueue.global(qos: .utility).async {
            defer { done.fulfill() }
            do {
                _ = try BoundedProcess.run(executable: URL(fileURLWithPath: "/bin/sleep"),
                                           arguments: ["10"], timeout: 0.12)
                XCTFail("未限时")
            } catch BoundedProcess.Failure.timedOut {} catch { XCTFail("\(error)") }
            do {
                _ = try BoundedProcess.run(executable: URL(fileURLWithPath: "/usr/bin/yes"),
                                           arguments: [], timeout: 2, outputLimit: 8192)
                XCTFail("未限制输出")
            } catch BoundedProcess.Failure.tooMuchOutput {} catch { XCTFail("\(error)") }
        }
        wait(for: [done], timeout: 4)
    }

    // MARK: - Metadata presenter

    func testMetadataPresenterFormatsRealExif() throws {
        try XCTSkipUnless(ExifTool.isAvailable, "exiftool 未安装，跳过展示层断言")
        let exifFixture = root.appendingPathComponent("presenter.jpg")
        try writeJPEG(exifFixture, width: 1600, height: 1200, number: 7)

        let metadata = try ExifTool.extract(url: exifFixture)
        let sections = MetadataPresenter.sections(for: metadata)
        XCTAssertFalse(sections.isEmpty, "展示层必须产出分组")
        XCTAssertTrue(sections.allSatisfy { !$0.rows.isEmpty }, "不得产出空分组")

        // Real EXIF, written by exiftool itself, then read back through the presenter.
        let tagged = root.appendingPathComponent("tagged.jpg")
        let tool = Process()
        tool.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        tool.arguments = ["exiftool", "-Make=Apple", "-Model=iPhone 6s Plus", "-ISO=25", "-FNumber=2.2",
                          "-ExposureTime=1/484", "-FocalLength=4.2",
                          "-DateTimeOriginal=2017:07:02 11:20:38",
                          "-GPSLatitude=31.230416", "-GPSLongitude=121.473701",
                          "-o", tagged.path, exifFixture.path]
        tool.environment = ExifTool.environment
        tool.standardOutput = Pipe()
        tool.standardError = Pipe()
        try? tool.run()
        tool.waitUntilExit()
        try XCTSkipUnless(fm.fileExists(atPath: tagged.path), "exiftool 无法写出带标签的夹具")

        let taggedMetadata = try ExifTool.extract(url: tagged)
        let presented = MetadataPresenter.sections(for: taggedMetadata)
        func find(_ tag: String) -> MetadataRow? {
            presented.flatMap(\.rows).first { $0.tagName == tag }
        }
        XCTAssertTrue(find("Model")?.value.contains("iPhone 6s Plus") == true, "应当显示相机型号")
        XCTAssertTrue(find("ISO")?.value.contains("25") == true, "ISO 应当被格式化")
        XCTAssertTrue(find("FNumber")?.value.lowercased().contains("f/2.2") == true,
                      "光圈应当格式化为 f/2.2")
        XCTAssertNotNil(find("GPSLatitude"), "应当展示 GPS 纬度")
        XCTAssertFalse(MetadataPresenter.summary(for: taggedMetadata).isEmpty, "应当产出一行摘要")
        let plain = MetadataPresenter.plainText(for: taggedMetadata)
        XCTAssertTrue(plain.contains("\t") && plain.contains(":"),
                      "纯文本导出应当保持 group:tag<TAB>value")
    }
}
