import XCTest
import AppKit
import ImageIO
@testable import PhotoBrowser
@testable import PhotoBrowserCore

final class MediaLimitTests: WallTestCase {
    // A synthetic little-endian TIFF directory. Only the two-colour 1024×139
    // JPEG XL strip is a rendered image. Sensor offsets are geometry fixtures.
    private func panorama(rgb: Bool = true, side: UInt32 = 43_962, badTile: Bool = false) -> Data {
        var data = Data(repeating: 0, count: 16_384)
        func put<T: FixedWidthInteger>(_ n: T, _ offset: Int) {
            withUnsafeBytes(of: n.littleEndian) { data.replaceSubrange(offset..<(offset+$0.count), with: $0) }
        }
        typealias Tag = (UInt16, UInt16, UInt32, UInt32)
        func directory(_ offset: Int, _ tags: [Tag]) {
            put(UInt16(tags.count), offset)
            for (i, tag) in tags.enumerated() {
                let p = offset + 2 + i * 12
                put(tag.0, p); put(tag.1, p + 2); put(tag.2, p + 4); put(tag.3, p + 8)
            }
        }
        put(UInt32(0x002a4949), 0); put(UInt32(8), 4)
        directory(8, [(254,4,1,1), (256,4,1,256), (257,4,1,35), (259,3,1,7),
                      (273,4,1,160), (274,3,1,1), (279,4,1,8), (330,4,2,200), (50706,1,4,0x0701)])
        put(UInt32(256), 200); put(UInt32(512), 204)
        let count: UInt32 = 86 * 12
        directory(256, [(254,4,1,0), (256,4,1,side), (257,4,1,5964), (258,3,3,220),
                        (259,3,1,52546), (262,3,1,34892), (277,3,1,3), (322,4,1,512), (323,4,1,512),
                        (324,4,count,2048), (325,4,count,7000)])
        for i in 0..<Int(count) {
            put(i == 0 && badTile ? UInt32.max : UInt32(12_000 + i), 2048 + i * 4)
            put(UInt32(1), 7000 + i * 4)
        }
        for i in 0..<3 { put(UInt16(16), 220 + i * 2); put(UInt16(8), 230 + i * 2) }
        let strip = Data(base64Encoded: "/wpQhP4HiAQIAgEAqAAAAEAERMADPABLEsWCBVJgxcaNMXjYGDfGGDcGbYwb9wIhAAAKEE0QZIQHJCHwga0FABgDBFYSwJKO168I/mH3Ux7nAAMEVhLAko7Xrwj+YfdTHucAgyvvJYHXrwj+YfdTHucAgyvvJYHXrwj+YfdTHucA")!
        directory(512, [(254,4,1,1), (256,4,1,1024), (257,4,1,139), (258,3,3,230),
                        (259,3,1,52546), (262,3,1,rgb ? 2 : 34892), (273,4,1,1024),
                        (277,3,1,3), (279,4,1,UInt32(strip.count)), (50970,4,1,2)])
        data.replaceSubrange(1024..<(1024+strip.count), with: strip)
        return data
    }

    @MainActor
    func testRenderedPanoramaUsesRealAspectAndClippedTileBoundaries() throws {
        let url = root.appendingPathComponent("wide.dng")
        let data = panorama()
        try data.write(to: url)
        let result = try XCTUnwrap(ThumbnailDecoder.decodeQuickly(url: url, maxPixelSize: 1536, minimumEdge: 480))
        XCTAssertEqual(result.bytesRead, data.count)
        XCTAssertEqual(result.image.width, 1024)
        XCTAssertEqual(result.image.height, 139)
        let preview = try PreviewDecoder.decodeNetwork(url: url, maxPixelSize: 8192, shouldContinue: { true })
        let detail = try XCTUnwrap(preview.detail)
        XCTAssertEqual(preview.sourcePixelSize, CGSize(width: 43_962, height: 5_964))
        let canvas = ImageCanvas(frame: CGRect(x: 0, y: 0, width: 1024, height: 768))
        canvas.display(preview.image, url: url, sourcePixelSize: preview.sourcePixelSize, detail: detail)
        XCTAssertNil(canvas.visibleDetailPixels)
        canvas.setZoom(try XCTUnwrap(canvas.pixelZoom))
        XCTAssertEqual(canvas.imageFrame.width * 2, 43_962, accuracy: 0.01)
        let middle = try XCTUnwrap(canvas.visibleDetailPixels)
        XCTAssertEqual(middle.midY, 2982, accuracy: 0.01)
        canvas.moveImage(dx: -90_000, dy: 90_000)
        let edge = try XCTUnwrap(detail.region(around: try XCTUnwrap(canvas.visibleDetailPixels)))
        XCTAssertEqual(edge.maxX, 43_962)
        XCTAssertEqual(edge.maxY, 5964)
        XCTAssertLessThanOrEqual(edge.width * edge.height, 8_000_000)
        XCTAssertNil(detail.region(around: CGRect(x: CGFloat.nan, y: 0, width: 5, height: 5)))
        canvas.display(nil)
        XCTAssertNil(canvas.detailSource)
        XCTAssertNil(canvas.visibleDetailPixels)
    }

    func testDamagedTilesNeverBecomeColourImagesOrTriggerSensorFallback() throws {
        let url = root.appendingPathComponent("bad.dng")
        try panorama(badTile: true).write(to: url)
        let reduced = try PreviewDecoder.decode(url: url, maxPixelSize: 1536)
        XCTAssertEqual(reduced.image.width, 1024)
        XCTAssertNil(reduced.detail)
        try panorama(rgb: false).write(to: url)
        XCTAssertThrowsError(try ThumbnailDecoder.decode(url: url, maxPixelSize: 1536)) {
            guard case MediaLimits.Limit.automatic = $0 else { return XCTFail("\($0)") }
        }
        try panorama(side: .max).write(to: url)
        XCTAssertThrowsError(try PreviewDecoder.decode(url: url, maxPixelSize: 1024)) {
            guard case MediaLimits.Limit.photo = $0 else { return XCTFail("\($0)") }
        }
    }

    @MainActor
    func testSinglePixelStripsRemainVisibleOnBothAxes() throws {
        let canvas = ImageCanvas(frame: CGRect(x: 0, y: 0, width: 800, height: 500))
        for (width, height) in [(1, 10_000), (10_000, 1)] {
            let url = root.appendingPathComponent("strip-\(width).png")
            let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.setFillColor(NSColor.red.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
            CGImageDestinationAddImage(dest, try XCTUnwrap(context.makeImage()), nil)
            XCTAssertTrue(CGImageDestinationFinalize(dest))
            let photo = try PreviewDecoder.decode(url: url, maxPixelSize: 2304)
            let tile = try ThumbnailDecoder.decode(url: url, maxPixelSize: 1536)
            XCTAssertEqual(min(tile.image.width, tile.image.height), 1)
            XCTAssertEqual(photo.sourcePixelSize, CGSize(width: width, height: height))
            canvas.display(photo.image, url: url, sourcePixelSize: photo.sourcePixelSize)
            XCTAssertGreaterThanOrEqual(min(canvas.imageFrame.width, canvas.imageFrame.height) * 2, 1)
        }
    }
}

extension MediaLimitTests {
    @MainActor
    func testPanelReadYieldsToLocalAndRejectsLateVersionOrUnneededRead() throws {
        let items = try MediaEnumerator.scan(library).filter(\.isPhoto)
        let image = try PreviewDecoder.decode(url: items[1].url, maxPixelSize: 512).image
        let started = expectation(description: "network read began")
        let returned = expectation(description: "network read cancelled")
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let loader = AuxiliaryPreview { item, _, volume, needed in
            if item == items[0] {
                XCTAssertEqual(volume, .network)
                started.fulfill()
                _ = gate.wait(timeout: .now() + 3)
                XCTAssertFalse(needed())
                returned.fulfill()
            } else if item == items[2] {
                try Data([255]).write(to: item.url, options: .atomic)
            } else {
                XCTAssertEqual(item, items[1])
                XCTAssertEqual(volume, .local)
            }
            return image
        }
        loader.load(items[0], edge: 512, volume: .network) { _ in XCTFail("旧文件结果不能到达面板") }
        wait(for: [started], timeout: 2)
        var local = false
        loader.load(items[1], edge: 512, volume: .local) { local = $0 === image }
        XCTAssertTrue(spin(seconds: 1) { local })
        gate.signal()
        wait(for: [returned], timeout: 1)
        var failed = false
        loader.load(items[2], edge: 512, volume: .local) { failed = $0 == nil }
        XCTAssertTrue(spin { failed })
        var hit = false
        loader.load(items[3], edge: 512, volume: .local, cached: { image }) { hit = $0 === image }
        XCTAssertTrue(spin { hit })
        loader.load(items[4], edge: 512, volume: .network) { _ in XCTFail("关闭窗口必须取消读取") }
        loader.cancel()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertFalse(loader.isPending)
    }

    func testLargeDisplayReturnsWarmPixelsBeforeFullFrameAndNeverDemotes() throws {
        let items = Array(try MediaEnumerator.scan(library).filter(\.isPhoto).prefix(4))
        let warm = try PreviewDecoder.decode(url: items[0].url, maxPixelSize: 64)
        let full = try PreviewDecoder.decode(url: items[0].url, maxPixelSize: 256)
        for edge in [5120, 6144] {
            let gate = DispatchSemaphore(value: 0)
            let lock = NSLock()
            var calls = [Int]()
            let pipeline = PreviewPipeline(memoryBudget: 192 * 1024 * 1024) { url, pixels in
                if url == items[1].url {
                    lock.withLock { calls.append(pixels) }
                    if pixels == edge { _ = gate.wait(timeout: .now() + 3) }
                }
                return pixels == edge ? full : warm
            }
            defer { gate.signal(); pipeline.suspend() }
            pipeline.reset(items: items, displayable: IndexSet(items.indices))
            _ = pipeline.select(index: 0, pixels: edge, direction: 1)
            XCTAssertTrue(spin { pipeline.cachedPreview(index: 1) === warm })
            XCTAssertTrue(pipeline.select(index: 1, pixels: edge, direction: 1) === warm)
            XCTAssertTrue(spin { lock.withLock { calls.count == 2 } })
            XCTAssertTrue(pipeline.cachedPreview(index: 1) === warm)
            gate.signal()
            XCTAssertTrue(spin { pipeline.cachedPreview(index: 1) === full })
            XCTAssertEqual(lock.withLock { calls }, [3072, edge])
            pipeline.setMemoryPressure(.critical)
            XCTAssertTrue(pipeline.cachedPreview(index: 1) === full)
            XCTAssertNil(pipeline.cachedPreview(index: 2))
        }
    }

    func testVisiblePhotosHavePriorityOverSpeculationOnLargeDisplaysAndWalls() throws {
        let files = try (0..<2).map { try writeJPEG(root.appendingPathComponent("priority-\($0).jpg")) }
        let frame = try PreviewDecoder.decode(url: files[0], maxPixelSize: 128)
        let gate = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var priorities = [URL: QualityOfService]()
        let detail = PreviewPipeline { url, _ in
            lock.withLock { priorities[url] = ImageDecodeWorker.priority }
            if url == files[0] { _ = gate.wait(timeout: .now() + 4) }
            return frame
        }
        defer { gate.signal(); detail.suspend() }
        detail.reset(files: files)
        _ = detail.select(index: 0, pixels: 6144, direction: 1)
        XCTAssertTrue(spin { lock.withLock { priorities[files[0]] != nil } })
        XCTAssertEqual(lock.withLock { priorities }, [files[0]: .userInitiated])
        gate.signal()
        XCTAssertTrue(spin { detail.cachedPreview(index: 1) != nil })
        XCTAssertEqual(lock.withLock { priorities[files[1]] }, .utility)

        lock.withLock { priorities.removeAll() }
        let tiles = ThumbnailPipeline(maxPixelSize: 128, decode: { url, _ in
            lock.withLock { priorities[url] = ImageDecodeWorker.priority }
            return frame
        }, boundedDecode: nil)
        defer { tiles.setPaused(true) }
        tiles.reset(files: files)
        tiles.request(indices: [1, 0], visibleCount: 1)
        XCTAssertTrue(spin { tiles.decodedCount == 2 })
        XCTAssertEqual(lock.withLock { priorities }, [files[0]: .utility, files[1]: .userInitiated])
        XCTAssertEqual(ImageDecodeWorker.priority, .utility)
    }

    func testArrivingSmallOriginalPromotesWithoutASecondNetworkRead() throws {
        let items = Array(try MediaEnumerator.scan(library).filter(\.isPhoto).prefix(3))
        let frame = try PreviewDecoder.decode(url: items[0].url, maxPixelSize: 2048)
        let pipeline = PreviewPipeline(memoryBudget: 64 * 1024 * 1024)
        let lock = NSLock()
        let gate = DispatchSemaphore(value: 0)
        var requests = [Int]()
        pipeline.decodeNetwork = { url, pixels, _ in
            if url == items[1].url {
                lock.withLock { requests.append(pixels) }
                _ = gate.wait(timeout: .now() + 3)
            }
            return frame
        }
        defer { gate.signal(); pipeline.suspend() }
        pipeline.reset(items: items, displayable: IndexSet(items.indices), volume: .network)
        _ = pipeline.select(index: 0, pixels: 6144, direction: 1)
        XCTAssertTrue(spin { lock.withLock { !requests.isEmpty } })
        XCTAssertNil(pipeline.select(index: 1, pixels: 6144, direction: 1))
        gate.signal()
        XCTAssertTrue(spin { pipeline.cachedPreview(index: 2) != nil })
        XCTAssertEqual(lock.withLock { requests }, [2048])
        XCTAssertTrue(pipeline.cachedPreview(index: 1) === frame)
    }
}

extension MediaLimitTests {
    func testDimensionsFileSizeAndMalformedWorkerFramesAreRejectedWithoutAllocation() throws {
        XCTAssertTrue(MediaLimits.accepts(width: 40_000, height: 12_800))
        XCTAssertTrue(MediaLimits.accepts(width: 131_072, height: 1))
        XCTAssertFalse(MediaLimits.accepts(width: 131_073, height: 1))
        XCTAssertFalse(MediaLimits.accepts(width: 40_000, height: 12_801))
        XCTAssertFalse(MediaLimits.accepts(width: Int.max, height: Int.max))
        XCTAssertFalse(MediaLimits.accepts(width: -1, height: 12))
        XCTAssertFalse(MediaLimits.accepts(width: 20, height: 0))
        XCTAssertNil(MediaLimits.dimensions([kCGImagePropertyPixelWidth: Double.infinity,
                                             kCGImagePropertyPixelHeight: Int.max]))
        for output in [Data(), Data([0, 0, 0, 0]), Data([255, 255, 255, 255, 0, 0]), Data([1, 0, 0, 0, 0, 0])] {
            XCTAssertThrowsError(try ImageDecodeWorker.unpack(output, maximum: 1024))
        }
        let huge = root.appendingPathComponent("sparse.tiff")
        try Data().write(to: huge)
        let handle = try FileHandle(forWritingTo: huge)
        try handle.truncate(atOffset: UInt64(MediaLimits.photoBytes) + 1)
        try handle.close()
        XCTAssertThrowsError(try PreviewDecoder.decode(url: huge, maxPixelSize: 100))
        XCTAssertThrowsError(try ThumbnailDecoder.decode(url: huge, maxPixelSize: 100, knownFileSize: 1))
    }

    func testSonyTypeHintSurvivesTheDescriptorBoundaryAndStaysScopedToARW() throws {
        let little = Data([0x49, 0x49, 42, 0, 8, 0, 0, 0])
        let big = Data([0x4d, 0x4d, 0, 42, 0, 0, 0, 8])
        func hint(_ format: PreviewFile.Format, _ bytes: Data) -> String? {
            (format.sourceOptions(header: bytes) as NSDictionary)[kCGImageSourceTypeIdentifierHint] as? String
        }
        for ext in ["ARW", "arw", "ArW"] {
            let url = root.appendingPathComponent("test.\(ext)")
            try little.write(to: url)
            let source = try PreviewFile(url: url, needed: { true })
            let argument = source.format.rawValue
            XCTAssertEqual(argument, "arw")
            let worker = try PreviewFile(taking: dup(source.fd), format: XCTUnwrap(.init(rawValue: argument)),
                                         byteLimit: 1024, needed: { true })
            let header = try worker.readPrefix(upTo: 8)
            XCTAssertEqual(hint(worker.format, header), "com.sony.arw-raw-image")
            XCTAssertEqual(hint(worker.format, big), "com.sony.arw-raw-image")
            XCTAssertNil(hint(worker.format, Data([0xff, 0xd8, 0xff, 0xe1])))
            XCTAssertNil(hint(worker.format, Data()))
            XCTAssertThrowsError(try PreviewDecoder.decode(url: url, maxPixelSize: 512),
                                 "A type hint must not turn a truncated header into an image")
        }
        for ext in ["tif", "TIFF", "DNG", "jpg", "nef"] {
            let format = PreviewFile.Format(url: root.appendingPathComponent("test.\(ext)"))
            XCTAssertNil(hint(format, little))
            XCTAssertEqual(format == .tiff, ["tif", "TIFF"].contains(ext))
        }
    }

    func testRenamedJPEGWithARWExtensionStillDecodesAsJPEG() throws {
        let url = try writeJPEG(root.appendingPathComponent("renamed.ARW"), width: 600, height: 400)
        let photo = try PreviewDecoder.decodeNetwork(url: url, maxPixelSize: 300, shouldContinue: { true })
        XCTAssertEqual(photo.image.width, 300)
        XCTAssertEqual(photo.image.height, 200)
        XCTAssertEqual(photo.sourcePixelSize, CGSize(width: 600, height: 400))
    }

    func testFullSizeARWUsesRenderedDimensionsAndValidatesTheRawExtent() throws {
        let jpeg = try Data(contentsOf: writeJPEG(root.appendingPathComponent("frame.jpg"),
                                                width: 1200, height: 800))
        let url = root.appendingPathComponent("camera.ARW")
        let offset = 300 * 1024
        let sensor = offset + jpeg.count
        var data = Data(repeating: 0, count: sensor + 1024 * 1024)
        func put<T: FixedWidthInteger>(_ n: T, _ p: Int) {
            withUnsafeBytes(of: n.littleEndian) { data.replaceSubrange(p..<(p + $0.count), with: $0) }
        }
        func directory(_ p: Int, _ fields: [(UInt16, UInt32)], next: UInt32 = 0) {
            put(UInt16(fields.count), p)
            for (i, field) in fields.enumerated() {
                let pos = p + 2 + i * 12
                put(field.0, pos); put(UInt16(4), pos + 2)
                put(UInt32(1), pos + 4); put(field.1, pos + 8)
            }
            put(next, p + 2 + fields.count * 12)
        }
        put(UInt32(0x002a4949), 0); put(UInt32(8), 4)
        directory(8, [(274, 6), (330, 128), (34665, 320)], next: 512)
        directory(128, [(254, 0), (256, 1280), (257, 896), (262, 32803),
                        (273, UInt32(sensor)), (279, 1024 * 1024)])
        directory(320, [(40962, 1200), (40963, 800)])
        directory(512, [(254, 1), (256, 1200), (257, 800), (259, 7), (262, 6), (277, 3),
                        (513, UInt32(offset)), (514, UInt32(jpeg.count))])
        data.replaceSubrange(offset..<sensor, with: jpeg)
        try data.write(to: url)
        let decoded = try PreviewDecoder.readPrimary(url: url, edge: 960, network: true,
                                                     thumbnail: false, shouldContinue: { true })
        XCTAssertEqual(decoded.preview.sourcePixelSize, CGSize(width: 800, height: 1200))
        XCTAssertEqual(decoded.preview.image.width, 640)
        XCTAssertEqual(decoded.preview.image.height, 960)
        XCTAssertEqual(decoded.bytesRead, 256 * 1024 + jpeg.count)
        // A truncated raw plane is not made valid by the presence of a complete JPEG.
        try data.prefix(sensor + 10).write(to: url)
        XCTAssertThrowsError(try PreviewDecoder.decodeNetwork(url: url, maxPixelSize: 960,
                                                              shouldContinue: { true }))
        // A reduced frame must not masquerade as a full-size preview.
        directory(320, [(40962, 4800), (40963, 3200)])
        try data.write(to: url)
        let file = try PreviewFile(url: url, needed: { true })
        let head = try file.readPrefix(upTo: 256 * 1024)
        XCTAssertNil(try RawPreviewExtractor.fullSizeARWPreview(head: head, file: file, edge: 960))
        XCTAssertEqual(file.bytesRead, head.count)
    }

    func testLargeJPEGChoosesWorkerFromHeaderAndOrdinaryPhotoReusesIt() throws {
        // Minimal SOF0 segment, no scan. Reading dimensions must not attempt a decode.
        func header(width: UInt16, height: UInt16) -> Data {
            Data([255,216,255,192,0,17,8, UInt8(height >> 8), UInt8(height & 255),
                  UInt8(width >> 8), UInt8(width & 255),3,1,34,0,2,17,1,3,17,1])
        }
        XCTAssertTrue(try ThumbnailDecoder.needsIsolation(header: header(width: 40_000, height: 12_800)))
        XCTAssertThrowsError(try ThumbnailDecoder.needsIsolation(header: header(width: 40_000, height: 12_801)))
        XCTAssertFalse(try ThumbnailDecoder.needsIsolation(header: header(width: 1600, height: 1200)))
        let url = try writeJPEG(root.appendingPathComponent("normal.jpg"))
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 384 * 1024)
        try handle.close()
        let file = try PreviewFile(url: url, needed: { true })
        XCTAssertFalse(try file.inspectHeader())
        let before = file.bytesRead
        XCTAssertEqual(before, 65_536)
        let chunk = try file.bytes(at: 0, count: before + 128)
        XCTAssertEqual(file.bytesRead, before + 128)
        XCTAssertEqual(chunk, try Data(contentsOf: url).prefix(before + 128))
        XCTAssertEqual(try file.bytes(at: 127, count: 400), chunk[127..<527])
        XCTAssertEqual(file.bytesRead, before + 128)
        let rendered = try PreviewDecoder.readPrimary(file: file, edge: 512, network: true, thumbnail: false)
        XCTAssertEqual(rendered.preview.image.width, 512)
    }

    func testMetadataCanReadAnIndexAtEOFWithoutReadingPixelDataAndRespectsCancellation() throws {
        // Keep the 3 MiB separating TIFF header and directory outside the read budget.
        let url = root.appendingPathComponent("late-index.tif")
        var table = Data(repeating: 0, count: 64)
        func put<T: FixedWidthInteger>(_ n: T, _ offset: Int) {
            withUnsafeBytes(of: n.littleEndian) { table.replaceSubrange(offset..<(offset+$0.count), with: $0) }
        }
        put(UInt16(4), 0)
        for (i, pair) in [(256, 40_000), (257, 12_800), (272, 0), (274, 6)].enumerated() {
            let p = 2 + 12 * i
            put(UInt16(pair.0), p)
            put(UInt16(pair.0 == 272 ? 2 : 4), p + 2)
            put(UInt32(pair.0 == 272 ? 4 : 1), p + 4)
            put(UInt32(pair.1), p + 8)
        }
        table.replaceSubrange(34..<38, with: [65, 66, 67, 0])
        try Data([73,73,42,0,0,0,48,0]).write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seek(toOffset: 3 * 1024 * 1024)
        try handle.write(contentsOf: table)
        try handle.close()

        let info = ThumbnailDecoder.imageInfo(for: url, byteLimit: 300 * 1024)
        XCTAssertEqual(info.dimensions?.width, 12_800)
        XCTAssertEqual(info.dimensions?.height, 40_000)
        XCTAssertEqual(info.metadata?.camera, "ABC")
        var checks = 0
        let cancelled = ThumbnailDecoder.metadataForInspection(of: url) {
            checks += 1
            return checks <= 4
        }
        XCTAssertNil(cancelled)
        XCTAssertEqual(ThumbnailDecoder.metadataForInspection(of: url, shouldContinue: { true })?.camera, "ABC")
    }

    func testPNGInspectionIncludesCheckedMetadataAfterTheImage() throws {
        // Independent RGB pixel with a little-endian eXIf chunk following IDAT.
        let url = root.appendingPathComponent("after.png")
        var png = try XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP478AAAAOBAUCnYaqpAAAAImVYSWZJSSoACAAAAAEAEAECAAgAAAAaAAAAAAAAAFRlc3RDYW0A7RUhNgAAAABJRU5ErkJggg=="))
        try png.write(to: url)
        XCTAssertEqual(ThumbnailDecoder.metadataForInspection(of: url, shouldContinue: { true })?.camera, "TestCam")
        png[png.count - 13] ^= 1
        try png.write(to: url)
        XCTAssertNil(ThumbnailDecoder.metadataForInspection(of: url, shouldContinue: { true })?.camera)
    }

    func testTruncatedMainJPEGIsRejectedEvenWithAnEmbeddedEndMarker() throws {
        let url = try writeJPEG(root.appendingPathComponent("primary.jpg"))
        let jpeg = try Data(contentsOf: url)
        let head = Data([0xff,0xd8,0xff,0xe2,0,8,0xff,0xd8,0xff,0xd9,0,0])
        let file = head + jpeg.dropFirst(2)
        try file.dropLast(2).write(to: url)
        XCTAssertThrowsError(try ThumbnailDecoder.decode(url: url, maxPixelSize: 512))
        XCTAssertThrowsError(try PreviewDecoder.decode(url: url, maxPixelSize: 512))
        XCTAssertNil(try ThumbnailDecoder.decodeQuickly(url: url, maxPixelSize: 512))
        // Some cameras append data to a valid primary JPEG.
        try (file + Data(repeating: 0, count: 160 * 1024)).write(to: url)
        XCTAssertEqual(try ThumbnailDecoder.decode(url: url, maxPixelSize: 512).image.width, 512)
        XCTAssertEqual(try PreviewDecoder.decode(url: url, maxPixelSize: 512).image.width, 512)

        // APP2 segments (e.g. a large profile) can push the first scan beyond 64 KiB.
        let segment = Data([0xff,0xe2,0xff,0xff]) + Data(repeating: 0, count: 65_533)
        var extended = head + segment + segment
        extended.append(jpeg.dropFirst(2))
        extended.append(Data(repeating: 0, count: 160 * 1024))
        try extended.write(to: url)
        let read = try PreviewDecoder.readPrimary(url: url, edge: 512, network: true, thumbnail: false,
                                                  shouldContinue: { true })
        XCTAssertEqual(read.preview.image.width, 512)
        XCTAssertEqual(read.preview.sourcePixelSize, CGSize(width: 1200, height: 800))
    }

    func testContainerLengthsRejectMissingPayloadWithoutLookingAtTheSubject() throws {
        let ftyp = Data([0,0,0,16] + Array("ftypheic".utf8) + [0,0,0,0])
        let mdat = Array("mdat".utf8)
        let valid = ftyp + Data([0,0,0,10] + mdat + [1,2])
        XCTAssertTrue(ImageIntegrity.complete(valid))
        XCTAssertFalse(ImageIntegrity.complete(valid.dropLast()))
        XCTAssertTrue(ImageIntegrity.complete(ftyp + Data([0,0,0,0] + mdat + [1,2])))
        let wide = ftyp + Data([0,0,0,1] + mdat + [0,0,0,0,0,0,0,17,1])
        XCTAssertTrue(ImageIntegrity.complete(wide))
        XCTAssertFalse(ImageIntegrity.complete(wide.dropLast()))
        XCTAssertFalse(ImageIntegrity.complete(ftyp + Data([0,0,0,1] + mdat + Array(repeating: 255, count: 8))))
        let bmp = Data([66,77,16,0,0,0,0,0,0,0,14,0,0,0,0,0])
        XCTAssertTrue(ImageIntegrity.complete(bmp))
        XCTAssertFalse(ImageIntegrity.complete(bmp.dropLast()))
    }

    func testTruncatedPNGDoesNotBecomeBlackPixelsAndValidStripReachesOneToOne() throws {
        let file = root.appendingPathComponent("line.png")
        let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 10_000,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1, height: 10_000))
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        let full = try PreviewDecoder.decode(url: file, maxPixelSize: MediaLimits.stripSide)
        XCTAssertEqual(full.image.height, 10_000)
        XCTAssertEqual(full.image.width, 1)
        let data = try Data(contentsOf: file)
        try data.dropLast(12).write(to: file)
        XCTAssertThrowsError(try PreviewDecoder.decode(url: file, maxPixelSize: 512))
        XCTAssertThrowsError(try ThumbnailDecoder.decode(url: file, maxPixelSize: 512))
        XCTAssertNil(try ThumbnailDecoder.decodeQuickly(url: file, maxPixelSize: 512))
    }

    func testWorkerPreservesOrientationColourAndCanBeCancelledWithoutBlockingTheNextPhoto() throws {
        let original = library.appendingPathComponent("Photo1.jpg")
        let reference = try PreviewDecoder.decode(url: original, maxPixelSize: 256)
        let source = try PreviewFile(url: original, needed: { true })
        XCTAssertTrue(ImageDecodeWorker.isAvailable)
        let first = try ImageDecodeWorker.read(file: source, edge: 256, network: false, thumbnail: false)
        XCTAssertEqual(first.preview.sourcePixelSize, reference.sourcePixelSize)
        XCTAssertEqual(first.preview.image.width, reference.image.width)
        XCTAssertEqual(first.preview.image.height, reference.image.height)
        XCTAssertEqual(first.preview.image.dataProvider?.data as Data?, reference.image.dataProvider?.data as Data?)
        let lock = NSLock()
        var reads = 0
        let stopped = try PreviewFile(url: original) { lock.withLock { reads += 1; return reads <= 4 } }
        XCTAssertThrowsError(try ImageDecodeWorker.read(file: stopped, edge: 256, network: true, thumbnail: true)) {
            XCTAssertTrue($0 is CancellationError)
        }
        let next = try ImageDecodeWorker.read(file: source, edge: 128, network: true, thumbnail: true)
        XCTAssertEqual(next.preview.image.width, 128)
        XCTAssertGreaterThan(next.bytesRead, 0)
    }

    func testBlockedRAWsLeaveCapacityForVisibleJPEGOnTheSameShare() throws {
        let names = ["1.rw2", "2.orf", "3.dng", "4.srw2", "ready.jpg"]
        let files = names.map { name in
            MediaItem(url: root.appendingPathComponent(name, isDirectory: false), name: name,
                      kind: MediaKind(extension: (name as NSString).pathExtension), isDirectory: false,
                      size: 128 * 1024 * 1024, modified: Date(), created: Date(), fileID: 0)
        }
        let jpg = try writeJPEG(files[4].url, width: 128, height: 64)
        let photo = try XCTUnwrap(MediaEnumerator.scan(root).first { $0.url == jpg })
        let pipeline = ThumbnailPipeline(maxPixelSize: 128)
        pipeline.configureMediaDecoding(volume: .network, tier: .large)
        pipeline.maxConcurrentJobs = 3
        let gate = DispatchSemaphore(value: 0)
        let read = try XCTUnwrap(pipeline.cancellableBoundedDecode)
        pipeline.cancellableQuickDecode = nil
        pipeline.cancellableBoundedDecode = { url, edge, stamp, needed in
            if url == jpg { return try read(url, edge, stamp, needed) }
            _ = gate.wait(timeout: .now() + 4)
            throw CancellationError()
        }
        defer { pipeline.setPaused(true); for _ in 0..<4 { gate.signal() } }
        pipeline.reset(items: Array(files.prefix(4)) + [photo])
        pipeline.request(indices: [0, 1, 2, 3, 4])
        XCTAssertTrue(spin(seconds: 1) { pipeline.preview(at: 4) != nil })
        let stale = photo.version
        try Data([1, 2, 3]).write(to: jpg, options: .atomic)
        XCTAssertThrowsError(try read(jpg, 128, stale, { true }))
    }
}

extension MediaLimitTests {
    /// Independent 16-bit TIFF. A single strip starts at 256, red at the top and
    /// blue at the bottom. Orientation 6 moves the top of the image to the right.
    private func makeStripFile(width: Int = 4096, height: Int = 1500, orientation: UInt32 = 6) throws -> URL {
        let file = root.appendingPathComponent("strip.tif")
        var data = Data(repeating: 0, count: 256)
        func put<T: FixedWidthInteger>(_ value: T, at byte: Int) {
            withUnsafeBytes(of: value.littleEndian) { data.replaceSubrange(byte..<(byte + $0.count), with: $0) }
        }
        let fields: [(UInt16, UInt16, UInt32, UInt32)] = [
            (256,4,1,UInt32(width)), (257,4,1,UInt32(height)), (258,3,3,200), (259,3,1,1), (262,3,1,2),
            (273,4,1,256), (274,3,1,orientation), (277,3,1,3), (278,4,1,UInt32(height)),
            (279,4,1,UInt32(width * height * 6)), (284,3,1,1)
        ]
        put(UInt32(0x002a4949), at: 0)
        put(UInt32(8), at: 4)
        put(UInt16(fields.count), at: 8)
        for (i, field) in fields.enumerated() {
            let offset = 10 + i * 12
            put(field.0, at: offset)
            put(field.1, at: offset + 2)
            put(field.2, at: offset + 4)
            put(field.3, at: offset + 8)
        }
        for i in 0..<3 { put(UInt16(16), at: 200 + 2 * i) }
        try data.write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        for channel in [0, 4] {
            var line = Data(repeating: 0, count: width * 6)
            for x in 0..<width {
                line[x * 6 + channel] = 255
                line[x * 6 + channel + 1] = 255
            }
            for _ in 0..<(height / 2) { try handle.write(contentsOf: line) }
        }
        return file
    }

    func testWideTIFFOneRowTileIncludesBothHalvesWithinReadBudget() throws {
        let url = try makeStripFile(width: 131_072, height: 96, orientation: 1)
        for network in [false, true] {
            let (frame, bytes) = try PreviewDecoder.readPrimary(url: url, edge: 512, network: network,
                                                                 thumbnail: true, shouldContinue: { true })
            XCTAssertEqual(frame.sourcePixelSize, CGSize(width: 131_072, height: 96))
            XCTAssertEqual(frame.image.width, 512)
            XCTAssertEqual(frame.image.height, 1)
            XCTAssertEqual(frame.isQuick, network)
            if network { XCTAssertLessThanOrEqual(bytes, 6 * 1024 * 1024 + 256) }
            let data = try XCTUnwrap(frame.image.dataProvider?.data)
            let rgba = try XCTUnwrap(CFDataGetBytePtr(data))
            XCTAssertEqual(Int(rgba[256 * 4]), 128, accuracy: 12)
            XCTAssertEqual(Int(rgba[256 * 4 + 2]), 128, accuracy: 12)
            XCTAssertLessThan(Int(rgba[256 * 4 + 1]), 4)
        }
    }

    func testLargeStripTIFFHasCorrectColoursAfterRotationAndSamplesOnlyTheNetworkOverview() throws {
        let file = try makeStripFile()
        let local = try PreviewDecoder.decode(url: file, maxPixelSize: 1536)
        XCTAssertEqual(local.sourcePixelSize, CGSize(width: 1500, height: 4096))
        XCTAssertEqual(local.image.height, 1536)
        XCTAssertFalse(local.isQuick)
        let remote = try PreviewDecoder.decodeNetwork(url: file, maxPixelSize: 1536, shouldContinue: { true })
        XCTAssertEqual(remote.sourcePixelSize, local.sourcePixelSize)
        let tile = try ThumbnailDecoder.decode(url: file, maxPixelSize: 1536, network: true)
        XCTAssertLessThanOrEqual(tile.bytesRead, 6 * 1024 * 1024 + 1024)
        XCTAssertEqual(tile.sourceDimensions?.height, 4096)
        XCTAssertEqual(tile.image.width, 128)
        for image in [local.image, remote.image, tile.image] {
            var bytes = [UInt8](repeating: 0, count: 32)
            try bytes.withUnsafeMutableBytes { raw in
                let context = try XCTUnwrap(CGContext(data: raw.baseAddress, width: 8, height: 1,
                    bitsPerComponent: 8, bytesPerRow: 32, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(image, in: CGRect(x: 0, y: 0, width: 8, height: 1))
            }
            XCTAssertGreaterThan(bytes[2], 225)
            XCTAssertLessThan(bytes[0], 30)
            XCTAssertGreaterThan(bytes[28], 225)
            XCTAssertLessThan(bytes[30], 30)
        }
        let stopped = try PreviewFile(url: file, byteLimit: 512 * 1024, needed: { true })
        XCTAssertThrowsError(try StripTIFF.decode(stopped, edge: 1536, network: false, thumbnail: true)) {
            guard case MediaLimits.Limit.readBudget = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertLessThanOrEqual(stopped.bytesRead, 512 * 1024)
    }
}
