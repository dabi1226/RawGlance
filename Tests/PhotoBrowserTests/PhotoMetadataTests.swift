import XCTest
import Foundation
import CoreGraphics
import ImageIO
@testable import PhotoBrowserCore

final class PhotoMetadataTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PhotoMetadata-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func item(_ name: String, size: Int64 = 42, modified: Double = 1_700_000_000) -> MediaItem {
        let url = root.appendingPathComponent(name, isDirectory: false)
        let time = Date(timeIntervalSince1970: modified)
        return MediaItem(url: url, name: url.lastPathComponent, kind: .image, isDirectory: false,
                         size: size, modified: time, created: time, fileID: 1)
    }

    func testFileSpecsFormatMachineValuesAndBatchUsesTheSameLens() throws {
        let tags = [("Make", "Canon"), ("Model", "Canon EOS R5"), ("FocalLength", "50"),
                    ("FNumber", "2.8"), ("ExposureTime", "0.00206611570247934"), ("ISO", "640"),
                    ("ColorSpace", "1"), ("ImageSize", "4032 3024")].map {
            ExifTag(group: "EXIF", name: $0.0, raw: $0.1)
        } + [ExifTag(group: "Composite", name: "LensID", raw: "125")]
        let meta = ExifMetadata(executable: "exiftool", version: nil, tags: tags, invocation: "")
        let fields = MetadataPresenter.fileSpecifications(for: meta).map(\.value)
        XCTAssertTrue(fields.contains("Canon EOS R5"))
        XCTAssertTrue(fields.contains("4032×3024"))
        XCTAssertTrue(fields.contains("sRGB"))
        let exposure = try XCTUnwrap(fields.first(where: { $0.contains("ISO 640") }))
        for v in ["50 mm", "f/2.8", "1/484 s"] { XCTAssertTrue(exposure.contains(v), exposure) }
        let batch = try JSONSerialization.data(withJSONObject: [
            ["SourceFile": "/tmp/camera", "Composite:LensID": 125, "XMP:ContentIdentifier": "wrong"],
            ["SourceFile": "/tmp/ignored", "ExifTool:Error": "bad file"]])
        let rows = try ExifTool.inspectionMetadata(from: batch, cancelled: { false })
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows["/tmp/camera"]?.lens, PhotoMetadata(exif: meta).lens)
        XCTAssertNil(rows["/tmp/camera"]?.liveID)
    }

    func testOnlyMakerNoteCanSupplyStillContentIdentifier() {
        let xmp = ExifTag(group: "XMP", name: "ContentIdentifier", raw: "unrelated")
        let apple = ExifTag(group: "MakerNotes", name: "ContentIdentifier", raw: "paired")
        func info(_ tags: [ExifTag]) -> PhotoMetadata {
            PhotoMetadata(exif: ExifMetadata(executable: "exiftool", version: nil, tags: tags, invocation: ""))
        }
        XCTAssertNil(info([xmp]).liveID)
        XCTAssertEqual(info([xmp, apple]).liveID, "paired")
    }

    func testLivePhotoIdentifierAndOriginalCaptureDay() {
        let properties: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "  Example Camera  "],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifLensModel: "Lens 35mm",
                                              kCGImagePropertyExifDateTimeOriginal: "2024:02:29 23:59:59"],
            kCGImagePropertyMakerAppleDictionary: ["17": "  live-pair  "]
        ]
        let info = PhotoMetadata(properties: properties)
        XCTAssertEqual(info, PhotoMetadata(camera: "Example Camera", lens: "Lens 35mm",
                                           date: "2024-02-29 23:59:59", liveID: "live-pair"))
        XCTAssertEqual(info.date, "2024-02-29")
        XCTAssertEqual(info.captureTimestamp, "2024-02-29 23:59:59")
        let alternate: [CFString: Any] = [kCGImagePropertyMakerAppleDictionary: ["ContentIdentifier": "pair"]]
        XCTAssertEqual(PhotoMetadata(properties: alternate).liveID, "pair")
        XCTAssertNil(PhotoMetadata.standardizedDate("2023:02:29 15:00:00"))
        XCTAssertNil(PhotoMetadata.standardizedDate("0000:00:00 00:00:00"))
        XCTAssertEqual(PhotoMetadata.standardizedDate("2024-04-30T23:59:59-09:00"), "2024-04-30")
        XCTAssertEqual(PhotoMetadata(properties: [:]), PhotoMetadata())
    }

    func testCameraClockUsesOriginalDayAndPreservesAvailablePrecision() throws {
        let tag = ExifTag(group: "EXIF", name: "DateTimeOriginal", raw: "2024-04-30T23:59:59.250-09:00")
        let info = PhotoMetadata(exif: ExifMetadata(executable: "exiftool", version: nil, tags: [tag], invocation: ""))
        XCTAssertEqual(info.date, "2024-04-30")
        XCTAssertEqual(info.captureTimestamp, "2024-04-30 23:59:59")
        XCTAssertEqual(PhotoMetadata(date: "2025:01:01 00:00:00+08:00").captureTimestamp, "2025-01-01 00:00:00")
        for partial in ["", " 23:15", " 24:00:00", " 06:60:01", " 08:32:60", " XX:YY:ZZ"] {
            XCTAssertEqual(PhotoMetadata(date: "2024-04-30" + partial).captureTimestamp, "2024-04-30")
        }
        XCTAssertNil(PhotoMetadata(date: "2023:02:29 15:00:00").captureTimestamp)
        XCTAssertNil(PhotoMetadata().captureTimestamp)
        let old = try JSONDecoder().decode(PhotoMetadata.self, from: Data(#"{"date":"2024-04-30","inspected":true}"#.utf8))
        XCTAssertEqual(old.captureTimestamp, "2024-04-30")
        XCTAssertEqual(old.merging(info).captureTimestamp, info.captureTimestamp)
        XCTAssertEqual(info.merging(old).captureTimestamp, info.captureTimestamp)
        let changedDay = PhotoMetadata(date: "2024-05-01", inspected: true)
        XCTAssertEqual(info.merging(changedDay).captureTimestamp, "2024-05-01")
        XCTAssertEqual(changedDay.merging(info).captureTimestamp, "2024-05-01")
        let manual = PhotoMetadata(date: "2024-04-30 12:00:01", inspected: true)
        XCTAssertEqual(manual.merging(info).captureTimestamp, manual.captureTimestamp)
        XCTAssertEqual(info.merging(manual).captureTimestamp, manual.captureTimestamp)
    }

    func testDayOnlyCacheCanGainClockTimeWithoutReadingOriginal() throws {
        let photo = item("offline.heic")
        let day = PhotoMetadata(date: "2019-12-31", inspected: true)
        let full = PhotoMetadata(date: "2019:12:31 23:56:07")
        let cache = ThumbnailCache(root: root)
        cache.mergePhotoMetadata([(photo, day)])
        let dayCost = cache.photoMetadataBytes
        let reopened = ThumbnailCache(root: root)
        XCTAssertEqual(reopened.photoMetadata(for: [photo])[photo.url]?.captureTimestamp, "2019-12-31")
        reopened.mergePhotoMetadata([(photo, full), (photo, day)])
        XCTAssertEqual(reopened.photoMetadataCount, 1)
        XCTAssertEqual(reopened.photoMetadataBytes, dayCost + 9)
        XCTAssertEqual(reopened.allocatedBytes, reopened.photoMetadataBytes)
        let stored = try XCTUnwrap(ThumbnailCache(root: root).photoMetadata(for: [photo])[photo.url])
        XCTAssertEqual(stored.captureTimestamp, "2019-12-31 23:56:07")
        XCTAssertEqual(stored.date, "2019-12-31")
        XCTAssertTrue(stored.inspected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: photo.url.path))
    }

    /// IFD0 的 Model 与 Exif IFD 的 DateTimeOriginal、LensModel 都来自同一份已读缓冲区。
    private func makeTIFF() -> Data {
        var data = Data([0x49, 0x49, 42, 0, 8, 0, 0, 0])
        func u16(_ value: UInt16) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func u32(_ value: UInt32) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        // 两个 IFD 各 30 字节，Exif IFD 从 38 开始，字符串从 68 开始。
        u16(2)
        u16(0x0110); u16(2); u32(8); u32(68)
        u16(0x8769); u16(4); u32(1); u32(38)
        u32(0)
        u16(2)
        u16(0x9003); u16(2); u32(20); u32(76)
        u16(0xA434); u16(2); u32(6); u32(96)
        u32(0)
        data.append(contentsOf: "CameraX\0".utf8)
        data.append(contentsOf: "2020:02:29 23:45:59\0".utf8)
        data.append(contentsOf: "LensY\0".utf8)
        return data
    }

    func testMetadataFromExistingIFDAndJPEGBuffer() throws {
        let tiff = makeTIFF()
        let expected = PhotoMetadata(camera: "CameraX", lens: "LensY", date: "2020-02-29 23:45:59")
        let ifd = try XCTUnwrap(RawPreviewExtractor.parseStandaloneTIFF(
            tiff, requireAuthenticRoot: true, includeExif: true))
        XCTAssertEqual(ifd.metadata, expected)
        XCTAssertEqual(ifd.metadata.date, "2020-02-29")
        XCTAssertEqual(ifd.metadata.captureTimestamp, "2020-02-29 23:45:59")

        let context = try XCTUnwrap(CGContext(data: nil, width: 128, height: 96, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.5, green: 0.4, blue: 0.7, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 128, height: 96))
        var jpeg = try XCTUnwrap(ThumbnailCache.encode(try XCTUnwrap(context.makeImage())))
        var app1 = Data([0xff, 0xe1, 0, UInt8(tiff.count + 8)])
        app1.append(contentsOf: "Exif\0\0".utf8)
        app1.append(tiff)
        jpeg.insert(contentsOf: app1, at: 2)
        let file = root.appendingPathComponent("test.jpg")
        try jpeg.write(to: file)
        let result = try ThumbnailDecoder.decode(url: file, maxPixelSize: 1536,
                                                 readBudget: ThumbnailDecoder.networkReadBudget,
                                                 knownFileSize: Int64(jpeg.count))
        XCTAssertEqual(result.bytesRead, jpeg.count)
        XCTAssertEqual(result.metadata, expected)
        XCTAssertEqual(result.metadata?.date, "2020-02-29")
        XCTAssertEqual(result.metadata?.captureTimestamp, "2020-02-29 23:45:59")
    }

    func testVersionedMergePreservesManualValuesAndEmptyAttempts() throws {
        let photo = item("a.jpg")
        let empty = item("b.heic")
        let cache = ThumbnailCache(root: root)
        XCTAssertTrue(cache.photoMetadata(for: [photo, empty]).isEmpty)
        cache.mergePhotoMetadata([(photo, PhotoMetadata(camera: "auto", date: "2023-11-26")),
                                  (empty, PhotoMetadata())])
        XCTAssertEqual(cache.photoMetadata(for: [empty])[empty.url]?.inspected, false)
        cache.mergePhotoMetadata([(photo, PhotoMetadata(camera: "manual", inspected: true)),
                                  (empty, PhotoMetadata(inspected: true))])
        cache.storePhotoMetadata(PhotoMetadata(camera: "old", lens: "35mm"), for: photo)
        cache.flush()
        XCTAssertEqual(cache.photoMetadataCount, 2)
        XCTAssertEqual(cache.entryCount, 0)
        XCTAssertEqual(cache.allocatedBytes, cache.photoMetadataBytes)
        XCTAssertGreaterThan(cache.photoMetadataBytes, 0)
        let reopened = ThumbnailCache(root: root)
        let values = reopened.photoMetadata(for: [photo, empty])
        XCTAssertEqual(values[photo.url], PhotoMetadata(camera: "manual", lens: "35mm",
                                                       date: "2023-11-26", inspected: true))
        XCTAssertEqual(values[empty.url], PhotoMetadata(inspected: true))
        XCTAssertNil(reopened.photoMetadata(for: [item("a.jpg", size: 43)])[photo.url])
        XCTAssertNil(reopened.photoMetadata(for: [item("a.jpg", modified: 1_700_000_000.125)])[photo.url])
        XCTAssertEqual(reopened.allocatedBytes, cache.allocatedBytes)
    }

    func testMemoryOnlyDoesNotBackfillMetadataOnReenable() {
        let cache = ThumbnailCache(root: root)
        let photo = item("a.jpg")
        cache.mergePhotoMetadata([(photo, PhotoMetadata(camera: "existing"))])
        XCTAssertTrue(cache.setByteLimit(0).succeeded)
        XCTAssertEqual(cache.photoMetadataCount, 0)
        XCTAssertEqual(cache.photoMetadata(for: [photo])[photo.url]?.camera, "existing")
        cache.storePhotoMetadata(PhotoMetadata(lens: "private", inspected: true), for: photo)
        cache.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.databasePath))
        XCTAssertTrue(cache.setByteLimit(1_073_741_824).succeeded)
        cache.mergePhotoMetadata([(photo, PhotoMetadata(date: "2024-10-01"))])
        XCTAssertEqual(cache.photoMetadata(for: [photo])[photo.url]?.lens, "private")
        let fresh = ThumbnailCache(root: root).photoMetadata(for: [photo])
        XCTAssertEqual(fresh[photo.url], PhotoMetadata(date: "2024-10-01"))
        XCTAssertTrue(cache.setByteLimit(0).succeeded)
        XCTAssertTrue(cache.purgeAll().succeeded)
        XCTAssertTrue(cache.photoMetadata(for: [photo]).isEmpty)
    }

    func testMetadataOnlyUsageSubtreePurgeAndBudget() throws {
        let cache = ThumbnailCache(root: root)
        let first = item("folder/child/photo.jpg")
        let other = item("folder2/photo.jpg")
        let folder = root.appendingPathComponent("folder", isDirectory: true)
        cache.mergePhotoMetadata([(first, PhotoMetadata(camera: "first")),
                                  (other, PhotoMetadata(camera: "other"))])
        XCTAssertEqual(cache.topLevelUsage().count, 2)
        let before = cache.cachedSubtree(of: folder)
        XCTAssertGreaterThan(before.bytes, 0)
        let removed = cache.purgeSubtree(of: folder)
        XCTAssertTrue(removed.succeeded, removed.failures.joined())
        XCTAssertEqual(removed.bytes, before.bytes)
        XCTAssertEqual(cache.photoMetadataCount, 1)
        XCTAssertNil(cache.photoMetadata(for: [first])[first.url])
        XCTAssertNotNil(cache.photoMetadata(for: [other])[other.url])
        XCTAssertTrue(cache.setByteLimit(1).succeeded)
        XCTAssertEqual(cache.allocatedBytes, 0)
        XCTAssertEqual(cache.photoMetadataCount, 0)
    }

    func testAutomaticExtractionNotifiesWithoutCachingBitmap() throws {
        let cache = ThumbnailCache(root: root, byteLimit: 0)
        let photo = item("from-list.jpg")
        let summary = PhotoMetadata(camera: "Example")
        let pixel = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        let pipeline = ThumbnailPipeline(boundedDecode: { _, _ in
            ThumbnailResult(image: pixel, source: .full, bytesRead: 80, sourceDimensions: (8, 8), metadata: summary)
        })
        pipeline.metadataCache = cache
        let changed = expectation(description: "异步摘要合并通知")
        let token = NotificationCenter.default.addObserver(forName: ThumbnailCache.photoMetadataDidChange,
                                                            object: nil, queue: .main) { note in
            guard (note.object as? ThumbnailCache) === cache else { return }
            let updates = note.userInfo?["updates"] as? [(MediaItem, PhotoMetadata)]
            XCTAssertEqual(updates?.first?.0, photo)
            XCTAssertEqual(updates?.first?.1, summary)
            changed.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(token) }
        pipeline.reset(items: [photo])
        pipeline.request(indices: [0])
        wait(for: [changed], timeout: 3)
        XCTAssertEqual(cache.photoMetadata(for: [photo])[photo.url], summary)
        XCTAssertEqual(cache.entryCount, 0)
    }
}
