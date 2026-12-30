import XCTest
import AppKit
import SQLite3
@testable import PhotoBrowserCore

/// 缩略图落盘缓存：第二次打开同一个目录不必再解码。
///
/// 设计第 5 节要求的唯一持久化就是它。键必须由"刚刚实时枚举到的那个文件"算出，所以文件被改
/// 过、换过、挪过，自然就是一次未命中——没有需要手工失效的东西。
final class ThumbnailCacheTests: XCTestCase {

    private var root: URL!
    private var cacheRoot: URL!
    private var photo: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ThumbnailCacheTests-\(UUID().uuidString)", isDirectory: true)
        cacheRoot = root.appendingPathComponent("Cache", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        photo = root.appendingPathComponent("photo.jpg")
        try writeJPEG(photo, width: 1200, height: 800)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    private func writeJPEG(_ url: URL, width: Int, height: Int) throws -> URL {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.3, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
            url as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    /// 一张用来当"缩略图"的小图。
    private func makeImage(_ edge: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: edge, height: edge,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.9, green: 0.4, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: edge, height: edge))
        return try XCTUnwrap(context.makeImage())
    }

    private func writeImage(_ image: CGImage, to url: URL) throws {
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
            url as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }

    /// 有噪点的图：纯色 JPEG 只有几 KB，撑不起"按字节回收"这条用例。
    private func makeNoisyImage(_ edge: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: edge, height: edge,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        for y in 0..<edge {
            for x in 0..<edge {
                seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                let value = CGFloat((seed >> 33) % 256) / 255
                context.setFillColor(CGColor(red: value, green: 1 - value, blue: value / 2, alpha: 1))
                context.fill(CGRect(x: x, y: y, width: 1, height: 1))
            }
        }
        return try XCTUnwrap(context.makeImage())
    }

    private func entry(pixelSize: Int) throws -> ThumbnailCache.Entry {
        let stamp = ThumbnailCache.stamp(of: photo)
        return ThumbnailCache.Entry(url: photo, pixelSize: pixelSize, image: try makeImage(pixelSize),
                                    stamp: stamp)
    }

    func testDelayedBadReadDoesNotRemoveANewerPublication() throws {
        let cache = ThumbnailCache(root: cacheRoot)
        defer { cache.closeTestDatabase() }
        let key = ThumbnailCache.Key(url: photo, pixelSize: 128)
        cache.store(try entry(pixelSize: 128))
        cache.flush()
        let stale = try XCTUnwrap(cache.registration(for: key))
        // The old reader returns after a replacement has already committed.
        cache.store(try entry(pixelSize: 128))
        cache.flush()
        let bytes = cache.allocatedBytes
        cache.drop(stale)
        cache.flush()
        XCTAssertEqual(cache.allocatedBytes, bytes)
        XCTAssertNotNil(cache.image(for: key))
    }

    func testRegistrationRequiresTheListedPathVersionAndSafeDimensions() throws {
        let cache = ThumbnailCache(root: cacheRoot)
        cache.store(try entry(pixelSize: 128))
        cache.flush()
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(cache.databasePath, &db, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        let key = ThumbnailCache.Key(url: photo, pixelSize: 128)
        let small = ThumbnailCache.Key(url: photo, pixelSize: 64)
        XCTAssertEqual(sqlite3_exec(db, "UPDATE cached_images SET source_width=9223372036854775807, source_height=13",
                                    nil, nil, nil), SQLITE_OK)
        XCTAssertNil(try XCTUnwrap(cache.image(for: key)).sourceDimensions)
        XCTAssertEqual(sqlite3_exec(db, "UPDATE cached_images SET source_path='/another.jpg'", nil, nil, nil), SQLITE_OK)
        XCTAssertNil(cache.image(for: key))
        XCTAssertNil(cache.image(for: small))
        XCTAssertFalse(cache.contains(key))
        cache.store(try entry(pixelSize: 128))
        cache.flush()
        XCTAssertEqual(sqlite3_exec(db, "UPDATE cached_images SET source_version='unknown'", nil, nil, nil), SQLITE_OK)
        XCTAssertNil(cache.image(for: key))
    }

    func testAlternateUnicodeSpellingInvalidatesBothKindsOfDiskCache() throws {
        // appendingPathComponent normalizes both spellings before they reach the cache.
        // A URL supplied by another application can retain its original percent encoding.
        let nfc = try XCTUnwrap(URL(string: root.absoluteString + "Caf%C3%A9/"))
        let nfd = try XCTUnwrap(URL(string: root.absoluteString + "Cafe%CC%81/"))
        XCTAssertFalse(nfc.browsingPath.utf8.elementsEqual(nfd.browsingPath.utf8))
        let index = DirectoryIndexCache(root: root.appendingPathComponent("Index"))
        let cache = ThumbnailCache(root: cacheRoot)
        let image = try makeImage(128)
        let stamp = ThumbnailCache.stamp(of: photo)
        for folder in [nfc, nfd] {
            index.store([], for: folder)
            _ = index.entryCount
            let url = try XCTUnwrap(URL(string: folder.absoluteString + "img.jpg"))
            cache.store(.init(url: url, pixelSize: 128, image: image, stamp: stamp))
        }
        cache.flush()
        XCTAssertEqual(cache.cachedSubtree(of: nfc).count, 2)
        XCTAssertEqual(cache.purgeSubtree(of: nfd).count, 2)
        index.invalidateDirectory(nfd)
        XCTAssertEqual(index.entryCount, 0)
        XCTAssertEqual(cache.entryCount, 0)
    }

    func testFolderThumbnailCanUseSampleWithoutLoadingFullListingFromDisk() throws {
        let index = DirectoryIndexCache(root: cacheRoot)
        let images = try MediaEnumerator.scan(root).filter { $0.url == photo }
        let now = try XCTUnwrap(DirectoryIndexCache.directoryModified(root))
        index.store(images, for: root)
        XCTAssertEqual(index.entryCount, 1)
        let next = DirectoryIndexCache(root: cacheRoot)
        next.storeFolderSample(images, for: root, directoryModified: now)
        XCTAssertEqual(next.cachedFolderSample(for: root, directoryModified: now), images)
        XCTAssertNil(next.memorySnapshot(for: root))
        XCTAssertEqual(next.localSnapshot(for: root)?.items, images)
    }

    func testInterruptedSchemaUpgradeKeepsExistingRowsAndFillsOnlyMissingColumns() throws {
        try FileManager.default.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        let path = cacheRoot.appendingPathComponent("thumbnails.sqlite").path
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        let schema = """
            CREATE TABLE cached_images (
                file_key TEXT PRIMARY KEY, source_path_hash TEXT NOT NULL, source_version TEXT NOT NULL,
                purpose TEXT NOT NULL, pixel_width INTEGER NOT NULL, pixel_height INTEGER NOT NULL,
                cache_path TEXT NOT NULL, renderer_version INTEGER NOT NULL, allocated_bytes INTEGER NOT NULL,
                last_used REAL NOT NULL, source_width INTEGER, origin TEXT);
            INSERT INTO cached_images VALUES ('abc','old','v','small',20,20,'old.jpg',
                \(ThumbnailCache.rendererVersion),123,0,4000,'full');
            """
        XCTAssertEqual(sqlite3_exec(db, schema, nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_close(db), SQLITE_OK)
        db = nil
        let cache = ThumbnailCache(root: cacheRoot)
        cache.flush()
        XCTAssertEqual(cache.allocatedBytes, 123)
        cache.store(try entry(pixelSize: 75))
        cache.flush()
        XCTAssertEqual(cache.storeWrites, 1)
        let reopened = ThumbnailCache(root: cacheRoot)
        defer { reopened.flush() }
        XCTAssertNotNil(reopened.image(for: .init(url: photo, pixelSize: 75)))
        XCTAssertEqual(reopened.allocatedBytes, cache.allocatedBytes)
        XCTAssertEqual(sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT source_width,source_height,origin,source_path FROM cached_images WHERE file_key='abc'",
                                         -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(statement, 0), 4000)
        XCTAssertEqual(sqlite3_column_type(statement, 1), SQLITE_NULL)
        XCTAssertEqual(sqlite3_column_type(statement, 3), SQLITE_NULL)
    }

    func testOpaqueColorAndPartiallyTransparentPixelPickDifferentFormats() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 37, height: 19, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setBlendMode(.copy)
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 37, height: 19))
        for alpha: CGFloat in [1, 0.5] {
            context.setFillColor(CGColor(gray: 1, alpha: alpha))
            context.fill(CGRect(x: 36, y: 0, width: 1, height: 1))
            let data = try XCTUnwrap(ThumbnailCache.encode(try XCTUnwrap(context.makeImage())))
            let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            XCTAssertEqual(CGImageSourceGetType(source) as String?, alpha == 1 ? "public.jpeg" : "public.png")
        }
    }

    func testOversizedDiskPreferenceCannotOverflowTheByteBudget() {
        let defaults = BrowserStorage.defaults
        let key = ThumbnailCache.limitDefaultsKey
        let old = defaults.object(forKey: key)
        defer { defaults.set(old, forKey: key) }
        defaults.set(Int.max, forKey: key)
        XCTAssertEqual(ThumbnailCache.preferredByteLimit, Int64(ThumbnailCache.defaultLimitGiB) << 30)
        defaults.set(0, forKey: key)
        XCTAssertEqual(ThumbnailCache.preferredByteLimit, 0)
    }

    func testRoundTripSurvivesAFreshInstance() throws {
        let first = ThumbnailCache(root: cacheRoot)
        first.store(try entry(pixelSize: 384))
        XCTAssertTrue(first.flush(), "写盘必须能同步收尾")

        // 换一个实例，模拟"关掉应用再打开"。
        let second = ThumbnailCache(root: cacheRoot)
        defer { second.flush() } // 等待读取命中后的 last_used 更新，再清理临时库。
        let key = ThumbnailCache.Key(url: photo, pixelSize: 384)
        XCTAssertTrue(second.contains(key), "重启之后必须命中")

        let hit = try XCTUnwrap(second.image(for: key), "命中时必须交出像素")
        XCTAssertEqual(hit.image.width, 384, "取回的尺寸必须和存进去的一致")
        XCTAssertEqual(hit.image.height, 384)
        XCTAssertFalse(hit.isQuick, "整文件解码存进去的，取回来不该被当成快捷预览")
    }

    func testListingEvictionKeepsRecentFoldersAndPendingDiskWrites() throws {
        let cache = DirectoryIndexCache(root: cacheRoot)
        let folders = (0...64).map { root.appendingPathComponent("Roll\($0)", isDirectory: true) }
        for folder in folders.dropLast() { cache.store([], for: folder) }
        XCTAssertNotNil(cache.memorySnapshot(for: folders[0]))
        cache.store([], for: folders[64])
        XCTAssertNotNil(cache.memorySnapshot(for: folders[0]))
        XCTAssertNil(cache.memorySnapshot(for: folders[1]))
        cache.releaseHistory(keeping: folders[64])
        XCTAssertNil(cache.memorySnapshot(for: folders[0]))
        XCTAssertNotNil(cache.memorySnapshot(for: folders[64]))
        XCTAssertEqual(cache.entryCount, 65, "回收内存不能丢弃已入队的清单")
        XCTAssertNotNil(cache.localSnapshot(for: folders[1]))
        cache.invalidateDirectory(folders[1])
        XCTAssertNil(cache.localSnapshot(for: folders[1]))
    }

    func testOversizedActiveListingIsNeverTruncatedAndDoesNotRetainHistory() throws {
        let cache = DirectoryIndexCache(root: cacheRoot, persistsToDisk: false)
        let other = root.appendingPathComponent("Old", isDirectory: true)
        cache.store([], for: other)
        let media = try XCTUnwrap(MediaEnumerator.scan(root).first)
        cache.store(Array(repeating: media, count: 100_001), for: root)
        XCTAssertNil(cache.memorySnapshot(for: other))
        XCTAssertEqual(cache.memorySnapshot(for: root)?.items.count, 100_001)
        cache.releaseHistory(keeping: root)
        XCTAssertEqual(cache.memorySnapshot(for: root)?.items.count, 100_001)
        cache.store([], for: other)
        XCTAssertNil(cache.memorySnapshot(for: root))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheRoot.path))
    }

    func testIndexCleanupLeavesUnrelatedPlistsAndDirectoriesWithCacheLikeNames() throws {
        let fm = FileManager.default
        let preserved = ["Work.plist", "Notes.plist.sb-backup/Trip.jpg",
                         "abc123.plist/Still.jpg", "123abc.plist.sb-XXXXXX/Hidden.jpg"]
        let bytes = try Data(contentsOf: photo)
        for relative in preserved {
            let url = cacheRoot.appendingPathComponent(relative)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: url)
        }
        let stray = cacheRoot.appendingPathComponent("abc123.plist.sb-8d12Ef")
        try Data([1, 2]).write(to: stray)
        let index = DirectoryIndexCache(root: cacheRoot)
        index.store([], for: root)
        XCTAssertEqual(index.entryCount, 1)
        XCTAssertFalse(fm.fileExists(atPath: stray.path))
        let foreign = cacheRoot.appendingPathComponent("face.plist")
        try bytes.write(to: foreign)
        let removed = index.removeAll()
        XCTAssertEqual(removed.count, 1)
        XCTAssertFalse(removed.succeeded, "不能确认归属的同名文件必须保留并报告")
        for relative in preserved + ["face.plist"] {
            XCTAssertEqual(try Data(contentsOf: cacheRoot.appendingPathComponent(relative)), bytes)
        }
    }

    func testRedirectedIndexRootRejectsReadsWritesAndPurge() throws {
        let fm = FileManager.default
        let outside = root.appendingPathComponent("Other", isDirectory: true)
        let original = DirectoryIndexCache(root: outside)
        original.store([], for: root)
        XCTAssertEqual(original.entryCount, 1)
        try fm.createSymbolicLink(at: cacheRoot, withDestinationURL: outside)
        let redirected = DirectoryIndexCache(root: cacheRoot)
        XCTAssertNil(redirected.localSnapshot(for: root))
        redirected.store([], for: outside)
        XCTAssertEqual(redirected.entryCount, 0)
        redirected.invalidateDirectory(root)
        XCTAssertFalse(redirected.removeAll().succeeded)
        XCTAssertEqual(original.entryCount, 1)
        XCTAssertNotNil(DirectoryIndexCache(root: outside).localSnapshot(for: root))
    }

    func testCollageSampleCannotPointIntoAnotherDirectory() throws {
        let index = DirectoryIndexCache(root: cacheRoot)
        let folder = root.appendingPathComponent("Another", isDirectory: true)
        let outside = try XCTUnwrap(MediaEnumerator.scan(root).first { $0.url == photo })
        index.storeFolderSample([outside], for: folder, directoryModified: 123)
        XCTAssertNil(index.cachedFolderSample(for: folder, directoryModified: 123))
        index.storeFolderSample([outside], for: root, directoryModified: 123)
        XCTAssertEqual(index.cachedFolderSample(for: root, directoryModified: 123), [outside])
    }

    func testListingFromAnotherFolderIsNotAnActionTargetAfterReopening() throws {
        let index = DirectoryIndexCache(root: cacheRoot)
        let folder = root.appendingPathComponent("Expected", isDirectory: true)
        let outside = try XCTUnwrap(MediaEnumerator.scan(root).first { $0.url == photo })
        // A bad record can have a valid header but point at a different parent.
        index.store([outside], for: folder)
        XCTAssertEqual(index.entryCount, 1)
        let reopened = DirectoryIndexCache(root: cacheRoot)
        XCTAssertNil(reopened.localSnapshot(for: folder))
        let original = try Data(contentsOf: photo)
        XCTAssertFalse(original.isEmpty)
        index.store([outside], for: root)
        XCTAssertEqual(index.entryCount, 2)
        XCTAssertEqual(reopened.localSnapshot(for: root)?.items, [outside])
    }

    func testConcurrentListingCountersAndClockRollback() {
        let cache = DirectoryIndexCache(root: cacheRoot, persistsToDisk: false)
        let entry = DirectoryIndexCache.prepareEntry([], for: root, volume: .local)
        XCTAssertFalse(DirectoryIndexCache.isFresh(entry, now: entry.scannedAt.addingTimeInterval(-60)))
        let missing = root.appendingPathComponent("NoRecord", isDirectory: true)
        DispatchQueue.concurrentPerform(iterations: 500) { _ in
            _ = cache.listing(for: missing)
        }
        XCTAssertEqual(cache.misses, 500)
    }

    func testEditedFileMissesByConstruction() throws {
        let cache = ThumbnailCache(root: cacheRoot)
        cache.store(try entry(pixelSize: 384))
        cache.flush()

        let before = ThumbnailCache.Key(url: photo, pixelSize: 384)
        XCTAssertTrue(cache.contains(before))

        // 路径变了，键就必须跟着变，旧像素不能被搬过来复用。缓存里没有"目录"、没有资产身份，
        // 所以不存在需要手工失效的登记——键自己就是失效规则。
        let moved = root.appendingPathComponent("renamed.jpg")
        try FileManager.default.moveItem(at: photo, to: moved)
        let after = ThumbnailCache.Key(url: moved, pixelSize: 384)
        XCTAssertNotEqual(before, after, "换了路径必须算出不同的键")
        XCTAssertFalse(cache.contains(after), "换了路径不得命中旧像素")

        // 同一路径、内容被改写。用有噪点的图重写，好让字节数真的变——纯色 JPEG 写两次是
        // 一模一样的字节，那样这条断言就没有意义了。
        let noise = try makeNoisyImage(400)
        try writeImage(noise, to: photo)
        // 时间的可分辨度和 URL 的取值缓存都会让"刚写完"看起来和之前一样，所以等一下，
        // 并且先证明 mtime 真的变了——否则这条用例测的不是缓存。
        Thread.sleep(forTimeInterval: 1.1)
        // 注意用 stamp 而不是 `URL.resourceValues`：后者会缓存，改写之后仍报旧值。
        let afterModified = ThumbnailCache.stamp(of: photo).modified
        XCTAssertNotEqual(before.stamp.modified, afterModified,
                          "改写之后 mtime 必须变（before=\(before.stamp.modified) after=\(afterModified)）")

        let rewrittenKey = ThumbnailCache.Key(url: photo, pixelSize: 384)
        XCTAssertNotEqual(before, rewrittenKey, "改写过的文件必须算出不同的键")
        XCTAssertFalse(cache.contains(rewrittenKey), "改写过的文件不得命中旧像素")
    }

    /// 快捷预览也要留：它是每次启动最先上屏的东西，取它同样要读一次文件。但必须记住它是
    /// 快捷预览，否则下一次启动会以为解码已经完成、不再升级，照片墙就一直是糊的。
    func testQuickPassIsCachedAndStillMarkedQuick() throws {
        let cache = ThumbnailCache(root: cacheRoot)
        defer { cache.flush() }
        let stamp = ThumbnailCache.stamp(of: photo)
        cache.store(ThumbnailCache.Entry(url: photo, pixelSize: 384, image: try makeImage(160),
                                         source: .embedded, stamp: stamp))
        cache.flush()

        let key = ThumbnailCache.Key(url: photo, pixelSize: 384)
        let hit = try XCTUnwrap(cache.image(for: key), "快捷预览也要能命中")
        XCTAssertTrue(hit.isQuick, "存的是快捷预览，取回来必须还是快捷预览")
    }

    func testDifferentPixelSizesAreDifferentEntries() throws {
        let cache = ThumbnailCache(root: cacheRoot)
        cache.store(try entry(pixelSize: 256))
        cache.flush()
        XCTAssertTrue(cache.contains(ThumbnailCache.Key(url: photo, pixelSize: 256)))
        XCTAssertFalse(cache.contains(ThumbnailCache.Key(url: photo, pixelSize: 1024)),
                       "不同尺寸是不同用途，不能互相冒充")
        XCTAssertEqual(cache.entryCount, 1)
    }

    /// 登记还在、图片文件被人删了：只能算未命中，而且那条登记要清掉，不能永远返回空。
    func testRegistrationWithoutItsFileIsDropped() throws {
        let cache = ThumbnailCache(root: cacheRoot)
        cache.store(try entry(pixelSize: 384))
        cache.flush()
        let key = ThumbnailCache.Key(url: photo, pixelSize: 384)
        XCTAssertNotNil(cache.image(for: key))

        let blobs = FileManager.default.enumerator(at: cacheRoot.appendingPathComponent("thumbs"),
                                                   includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "jpg" } ?? []
        XCTAssertFalse(blobs.isEmpty, "应当有图片文件落盘（\(blobs.count)）")
        for blob in blobs { try FileManager.default.removeItem(at: blob) }

        XCTAssertNil(cache.image(for: key), "图片没了就必须算未命中")
        XCTAssertFalse(cache.contains(key), "坏死的那条登记应当被清掉")
    }

    func testPartiallyWrittenJPEGIsAMissEvenWhenDimensionsMatch() throws {
        let cache = ThumbnailCache(root: cacheRoot)
        defer { cache.closeTestDatabase() }
        cache.store(try entry(pixelSize: 384))
        cache.flush()
        let key = ThumbnailCache.Key(url: photo, pixelSize: 384)
        let folder = cacheRoot.appendingPathComponent("thumbs", isDirectory: true)
        let blobs = try XCTUnwrap(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil))
        let url = try XCTUnwrap(blobs.compactMap { $0 as? URL }.first { $0.pathExtension == "jpg" })
        let original = try Data(contentsOf: url)
        XCTAssertTrue(original.suffix(2).elementsEqual([0xff, 0xd9]))
        try original.dropLast(2).write(to: url)
        XCTAssertNil(cache.image(for: key))
        XCTAssertFalse(cache.contains(key))
        cache.store(try entry(pixelSize: 384))
        cache.flush()
        XCTAssertNotNil(cache.image(for: key))
    }

    func testMalformedThumbnailPathsNeverReachAnOriginalDuringReadReplacementOrPurge() throws {
        let cache = ThumbnailCache(root: cacheRoot)
        let original = try Data(contentsOf: photo)
        let key = ThumbnailCache.Key(url: photo, pixelSize: 128)
        func badRecord() throws {
            cache.store(try entry(pixelSize: 128))
            cache.flush()
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open_v2(cache.databasePath, &db, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
            defer { sqlite3_close(db) }
            XCTAssertEqual(sqlite3_exec(db, "UPDATE cached_images SET cache_path='../../photo.jpg'",
                                        nil, nil, nil), SQLITE_OK)
            XCTAssertEqual(sqlite3_changes(db), 1)
        }
        try badRecord()
        XCTAssertNil(cache.image(for: key))
        XCTAssertFalse(cache.contains(key))
        XCTAssertEqual(try Data(contentsOf: photo), original)
        try badRecord()
        cache.store(try entry(pixelSize: 128))
        cache.flush()
        XCTAssertNotNil(cache.image(for: key))
        XCTAssertEqual(try Data(contentsOf: photo), original)
        try badRecord()
        XCTAssertEqual(cache.purgeSubtree(of: root).count, 1)
        XCTAssertEqual(try Data(contentsOf: photo), original)
    }

    func testPendingClearNotificationDoesNotKeepTheDatabaseOpen() {
        weak var remaining: ThumbnailCache?
        autoreleasepool {
            let cache = ThumbnailCache(root: cacheRoot)
            cache.flush()
            remaining = cache
            XCTAssertTrue(cache.purgeAll().succeeded)
        }
        XCTAssertNil(remaining, "临时缓存生命周期结束时 SQLite 句柄必须能立即释放")
    }

    func testFullPurgeRemovesOnlyGeneratedTilesAndLeavesOtherContents() throws {
        let fm = FileManager.default
        let cache = ThumbnailCache(root: cacheRoot)
        cache.store(try entry(pixelSize: 128))
        cache.flush()
        let bucket = cache.thumbsRoot.appendingPathComponent("ab/cd", isDirectory: true)
        try fm.createDirectory(at: bucket, withIntermediateDirectories: true)
        let orphan = bucket.appendingPathComponent("abcdef.jpg")
        let part = bucket.appendingPathComponent(".\(UUID()).part")
        let unexpected = ["Untouched.jpg", "00bbccdd.png", ".keep.part"].map { bucket.appendingPathComponent($0) }
        let contents = try Data(contentsOf: photo)
        for url in unexpected + [orphan, part] { try contents.write(to: url) }
        let result = cache.purgeAll()
        XCTAssertTrue(result.succeeded, result.failures.joined())
        XCTAssertEqual(cache.entryCount, 0)
        XCTAssertFalse(fm.fileExists(atPath: orphan.path))
        XCTAssertFalse(fm.fileExists(atPath: part.path))
        for url in unexpected { XCTAssertEqual(try Data(contentsOf: url), contents) }
    }

    func testRedirectedRootAndDatabaseCannotBeUsedOrEmptied() throws {
        let fm = FileManager.default
        let other = root.appendingPathComponent("Other", isDirectory: true)
        let untouched = other.appendingPathComponent("thumbs/ab/cd/abcdef.jpg")
        try fm.createDirectory(at: untouched.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: photo, to: untouched)
        try fm.createSymbolicLink(at: cacheRoot, withDestinationURL: other)
        let cache = ThumbnailCache(root: cacheRoot, byteLimit: 0)
        XCTAssertFalse(cache.setByteLimit(1_073_741_824).succeeded)
        XCTAssertFalse(cache.purgeAll().succeeded)
        XCTAssertFalse(fm.fileExists(atPath: other.appendingPathComponent("thumbnails.sqlite").path))
        XCTAssertEqual(try Data(contentsOf: untouched), try Data(contentsOf: photo))
        try fm.removeItem(at: cacheRoot)
        try fm.createDirectory(at: cacheRoot, withIntermediateDirectories: false)
        let outside = other.appendingPathComponent("empty.sqlite")
        try Data().write(to: outside)
        try fm.createSymbolicLink(at: URL(fileURLWithPath: cache.databasePath), withDestinationURL: outside)
        XCTAssertFalse(cache.setByteLimit(1_073_741_824).succeeded)
        XCTAssertEqual(try Data(contentsOf: outside), Data())
    }

    func testCacheWillNotFollowRedirectedBucketOrRemoveDirectoryAsAThumbnail() throws {
        let cache = ThumbnailCache(root: cacheRoot)
        let fm = FileManager.default
        let entry = try entry(pixelSize: 200)
        cache.store(entry)
        cache.flush()
        let paths = try XCTUnwrap(fm.enumerator(at: cache.thumbsRoot, includingPropertiesForKeys: nil))
        let blob = try XCTUnwrap(paths.compactMap { $0 as? URL }.first { $0.pathExtension == "jpg" })
        let bucket = blob.deletingLastPathComponent()
        let outside = root.appendingPathComponent("Keep", isDirectory: true)
        try fm.moveItem(at: bucket, to: outside)
        let untouched = outside.appendingPathComponent(blob.lastPathComponent)
        let attributes = try fm.attributesOfItem(atPath: untouched.path)
        try fm.createSymbolicLink(at: bucket, withDestinationURL: outside)
        cache.store(entry)
        cache.flush()
        XCTAssertEqual(try fm.attributesOfItem(atPath: untouched.path)[.systemFileNumber] as? NSNumber,
                       attributes[.systemFileNumber] as? NSNumber)
        XCTAssertFalse(cache.purgeSubtree(of: root).succeeded)
        XCTAssertNil(cache.image(for: .init(url: photo, pixelSize: 200)))
        XCTAssertEqual(cache.entryCount, 0)
        XCTAssertTrue(fm.fileExists(atPath: untouched.path))

        try fm.removeItem(at: bucket)
        cache.store(entry)
        cache.flush()
        try fm.removeItem(at: blob)
        try fm.createDirectory(at: blob, withIntermediateDirectories: false)
        let child = blob.appendingPathComponent("keep.txt")
        try Data([42]).write(to: child)
        XCTAssertFalse(cache.purgeSubtree(of: root).succeeded)
        XCTAssertEqual(try Data(contentsOf: child), Data([42]))
    }

    /// 超限时按"最久没用"回收，而且只走登记表，不碰源目录。
    func testReclaimDropsTheLeastRecentlyUsed() throws {
        // 纯色图压缩率极高（2048² 才几 KB），所以这里把上限压到 512 KB 来驱动回收，
        // 而不是写出一 GB 的测试数据。
        let limit: Int64 = 512 * 1024
        let cache = ThumbnailCache(root: cacheRoot, byteLimit: limit)
        var urls: [URL] = []
        let noise = try makeNoisyImage(512)
        for round in 0..<40 {
            let url = try writeJPEG(root.appendingPathComponent("p\(round).jpg"),
                                    width: 1200, height: 800)
            urls.append(url)
            let stamp = ThumbnailCache.stamp(of: url)
            cache.store(ThumbnailCache.Entry(url: url, pixelSize: 512, image: noise,
                                             stamp: stamp))
            cache.flush()
        }

        let last = try XCTUnwrap(urls.last)
        XCTAssertGreaterThan(cache.allocatedBytes, 0)
        XCTAssertLessThanOrEqual(cache.allocatedBytes, limit,
                                 "回收之后占用必须回到上限之内（\(cache.allocatedBytes) 字节）")
        XCTAssertLessThan(cache.entryCount, urls.count, "超限之后必须真的丢掉了一些登记")
        XCTAssertTrue(cache.contains(ThumbnailCache.Key(url: last, pixelSize: 512)),
                      "最近写入的那条必须还在：回收是从最久没用的开始")
        let first = try XCTUnwrap(urls.first)
        XCTAssertFalse(cache.contains(ThumbnailCache.Key(url: first, pixelSize: 512)),
                       "最久没用的一条应当已经被回收")
    }
}

extension ThumbnailCacheTests {
    func testAtomicReplacementWithIdenticalSizeAndTimeMissesAllPriorVersions() throws {
        let fm = FileManager.default
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        try fm.setAttributes([.modificationDate: timestamp], ofItemAtPath: photo.path)
        func current() throws -> MediaItem {
            try XCTUnwrap(MediaEnumerator.scan(root).first { $0.url == photo })
        }
        let old = try current()
        let cache = ThumbnailCache(root: cacheRoot)
        let memory = ThumbnailMemoryStore(budget: 1_048_576)
        let frame = DecodedPreview(image: try makeImage(128))
        let pipeline = ThumbnailPipeline(maxPixelSize: 128)
        pipeline.reset(items: [old])
        ThumbnailMemoryStore.shared.store(frame, url: photo, version: old.version, edge: 128)
        XCTAssertTrue(pipeline.preview(at: 0, matching: old) === frame)
        cache.store(.init(url: photo, pixelSize: 128, image: frame.image, stamp: old.version))
        memory.store(frame, url: photo, version: old.version, edge: 128)
        cache.mergePhotoMetadata([(old, .init(camera: "old", liveID: "previous"))])
        cache.flush()
        XCTAssertNotNil(cache.image(for: .init(url: photo, pixelSize: 128)))
        XCTAssertNotNil(memory.preview(url: photo, version: old.version, edge: 128))
        XCTAssertEqual(cache.photoMetadata(for: [old])[photo]?.camera, "old")

        let replacement = Data(repeating: 42, count: Int(old.size))
        try replacement.write(to: photo, options: .atomic)
        try fm.setAttributes([.modificationDate: timestamp], ofItemAtPath: photo.path)
        let next = try current()
        XCTAssertEqual(next.size, old.size)
        XCTAssertEqual(next.modified, old.modified)
        XCTAssertNotEqual(next.fileID, old.fileID)
        XCTAssertFalse(DirectoryIndexCache.samplesStillMatch([old], in: root))
        XCTAssertFalse(old.version.matches(ThumbnailCache.stamp(of: photo)))
        XCTAssertFalse(old.version.matchesEntry(at: photo))
        XCTAssertTrue(next.version.matchesEntry(at: photo))
        XCTAssertNil(cache.image(for: .init(url: photo, pixelSize: 128)))
        XCTAssertNil(cache.image(for: .init(url: photo, pixelSize: 64)))
        XCTAssertNil(memory.preview(url: photo, version: next.version, edge: 128))
        XCTAssertNil(ThumbnailCache(root: cacheRoot).photoMetadata(for: [next])[photo])
        XCTAssertTrue(cache.photoMetadata(for: [next]).isEmpty)
        XCTAssertNil(pipeline.preview(at: 0, matching: next))
        XCTAssertEqual(try Data(contentsOf: photo), replacement)
    }

    func testThumbnailChecksTheCurrentEntryAndDoesNotFollowAnExchangedLink() throws {
        let fm = FileManager.default
        let link = root.appendingPathComponent("link.jpg")
        try fm.createSymbolicLink(at: link, withDestinationURL: photo)
        let files = try MediaEnumerator.scan(root)
        let original = try XCTUnwrap(files.first { $0.url == photo })
        let linked = try XCTUnwrap(files.first { $0.url == link })
        let remote = try XCTUnwrap(MediaEnumerator.scan(root, volume: .network).first { $0.url == photo })
        XCTAssertEqual(remote.fileID, 0)
        XCTAssertTrue(original.version.matchesEntry(at: photo))
        XCTAssertTrue(remote.version.matchesEntry(at: photo))
        XCTAssertTrue(linked.version.matchesEntry(at: link))
        XCTAssertFalse(original.version.matchesEntry(at: link))

        try fm.setAttributes([.modificationDate: original.modified.addingTimeInterval(4)], ofItemAtPath: photo.path)
        XCTAssertFalse(remote.version.matchesEntry(at: photo))
        XCTAssertFalse(original.version.matchesEntry(at: photo))
        try fm.removeItem(at: link)
        XCTAssertFalse(linked.version.matchesEntry(at: link))
        try fm.removeItem(at: photo)
        XCTAssertFalse(remote.version.matchesEntry(at: photo))
        try fm.createDirectory(at: photo, withIntermediateDirectories: false)
        XCTAssertFalse(ThumbnailCache.stamp(of: photo).matchesEntry(at: photo))
    }

    func testNetworkVersionRetainsItsExistingCacheFormatAndMatchesWithoutFileID() throws {
        let remote = try XCTUnwrap(MediaEnumerator.scan(root, volume: .network).first { $0.url == photo })
        XCTAssertEqual(remote.fileID, 0)
        XCTAssertEqual(remote.version.cacheKey, "\(remote.size)|\(remote.modifiedInterval.bitPattern)")
        XCTAssertTrue(remote.version.matches(ThumbnailCache.stamp(of: photo)))
        let local = try XCTUnwrap(MediaEnumerator.scan(root, volume: .local).first { $0.url == photo })
        XCTAssertEqual(local.version, ThumbnailCache.stamp(of: photo))
        XCTAssertNotEqual(remote.version.cacheKey, local.version.cacheKey)
    }

    func testLargerCompletedThumbnailServesSmallerRequests() throws {
        let cache = ThumbnailCache(root: cacheRoot)
        cache.store(try entry(pixelSize: 1536)); cache.flush()
        let smaller = try XCTUnwrap(cache.image(for: .init(url: photo, pixelSize: 512)))
        XCTAssertEqual(smaller.image.width, 1536)
        XCTAssertEqual(cache.entryCount, 1, "Changing display size must not duplicate a good large thumbnail")
    }

    func testLiveEnumerationVersionsMatchCacheAndReopenUsesSharedPixels() throws {
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000.123456)], ofItemAtPath: photo.path)
        let items = try MediaEnumerator.scan(root).filter { $0.url.lastPathComponent == "photo.jpg" }
        let item = try XCTUnwrap(items.first)
        let stamp = ThumbnailCache.stamp(of: photo)
        XCTAssertEqual(item.size, stamp.size)
        XCTAssertEqual(item.modifiedInterval, stamp.modified, "Bulk enumeration must retain subsecond precision")
        let disk = ThumbnailCache(root: cacheRoot)
        let first = ThumbnailPipeline(maxPixelSize: 512, diskCache: disk, boundedDecode: nil)
        first.reset(items: items); first.request(indices: [0])
        let ready = expectation(description: "cold thumbnail")
        first.onReady = { _ in ready.fulfill() }
        wait(for: [ready], timeout: 5)
        XCTAssertNotNil(first.preview(at: 0))
        XCTAssertTrue(disk.flush())
        let second = ThumbnailPipeline(maxPixelSize: 512, diskCache: disk, boundedDecode: nil)
        second.reset(items: try MediaEnumerator.scan(root).filter { $0.url == item.url })
        second.request(indices: [0])
        XCTAssertNotNil(second.preview(at: 0), "A warm memory hit publishes synchronously")
        XCTAssertNotNil(second.preview(at: 0, matching: item))
        let replacement = MediaItem(url: item.url, name: item.name, kind: item.kind, isDirectory: false,
                                    size: item.size + 1, modified: item.modified, created: item.created,
                                    fileID: item.fileID)
        XCTAssertNil(second.preview(at: 0, matching: replacement), "原地替换后不能借用旧像素")
        let other = MediaItem(url: root.appendingPathComponent("other.jpg"), name: "other.jpg",
                              kind: item.kind, isDirectory: false, size: item.size,
                              modified: item.modified, created: item.created, fileID: item.fileID)
        XCTAssertNil(second.preview(at: 0, matching: other), "隐藏视图的同一索引可能指向另一张照片")
        XCTAssertEqual(second.memoryHits, 1)
        XCTAssertEqual(second.diskHits, 0)
        XCTAssertEqual(second.sourceDecodes, 0)
    }

    func testMemoryOnlyZeroByteLimitPurgesExistingDiskCacheAndSkipsDiskWrites() throws {
        XCTAssertEqual(ThumbnailCache.defaultLimitGiB, 2, "默认本地磁盘缓存上限应为温和的 2 GiB")

        let cache = ThumbnailCache(root: cacheRoot, byteLimit: 64 * 1024 * 1024)
        cache.store(try entry(pixelSize: 384))
        XCTAssertTrue(cache.flush())
        let key = ThumbnailCache.Key(url: photo, pixelSize: 384)
        XCTAssertTrue(cache.contains(key))
        XCTAssertEqual(cache.entryCount, 1)
        XCTAssertGreaterThan(cache.allocatedBytes, 0)

        // 切换为 0（仅内存模式）：立刻清空磁盘缓存且后续写入不再落盘。
        cache.setByteLimit(0)
        XCTAssertTrue(cache.flush())
        XCTAssertEqual(cache.entryCount, 0)
        XCTAssertEqual(cache.allocatedBytes, 0)
        XCTAssertFalse(cache.contains(key))
        XCTAssertNil(cache.image(for: key))

        cache.store(try entry(pixelSize: 512))
        XCTAssertTrue(cache.flush())
        XCTAssertEqual(cache.entryCount, 0, "仅内存模式下不得再向 SQLite 或磁盘写入缩略图")
        XCTAssertEqual(cache.allocatedBytes, 0)

        // 目录清单缓存在仅内存模式下同样保留当前会话内存命中、但不落盘。
        let idxRoot = root.appendingPathComponent("IndexCache", isDirectory: true)
        let indexCache = DirectoryIndexCache(root: idxRoot, persistsToDisk: true)
        let items = try MediaEnumerator.scan(root)
        indexCache.store(items, for: root)
        XCTAssertEqual(indexCache.entryCount, 1)

        indexCache.setDiskPersistenceEnabled(false)
        XCTAssertEqual(indexCache.entryCount, 0, "关闭落盘后磁盘上的 .plist 应立即清理")
        XCTAssertEqual(indexCache.allocatedBytes(), 0)
        XCTAssertNotNil(indexCache.memorySnapshot(for: root), "当前会话内存中的目录清单仍保留供来回导航复用")

        let child = root.appendingPathComponent("Sub", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        indexCache.store([], for: child)
        XCTAssertEqual(indexCache.entryCount, 0, "仅内存模式下浏览新目录不得在磁盘生成 .plist")
    }

    func testSampleHistoryKeepsRecentlyViewedFoldersAndNeverEvictsTheFullListing() throws {
        let cache = DirectoryIndexCache(root: cacheRoot)
        func album(_ i: Int) -> URL { root.appendingPathComponent("Album\(i)", isDirectory: true) }
        let media = try MediaEnumerator.scan(root).filter { $0.kind == .image }
        cache.store(media, for: root)
        for i in 0..<DirectoryIndexCache.sampleLimit {
            cache.storeFolderSample([], for: album(i), directoryModified: 1)
        }
        XCTAssertNotNil(cache.cachedFolderSample(for: album(0), directoryModified: 1))
        cache.storeFolderSample([], for: album(10_001), directoryModified: 1)
        XCTAssertNil(cache.cachedFolderSample(for: album(1), directoryModified: 1))
        XCTAssertEqual(cache.memorySnapshot(for: root)?.items, media)
        XCTAssertTrue(cache.purgeSubtree(of: album(10_001)).succeeded)
        let next = DirectoryIndexCache(root: cacheRoot)
        XCTAssertNotNil(next.cachedFolderSample(for: album(0), directoryModified: 1))
        XCTAssertNil(next.cachedFolderSample(for: album(1), directoryModified: 1))
        XCTAssertNotNil(next.cachedFolderSample(for: album(DirectoryIndexCache.sampleLimit - 1), directoryModified: 1))
        XCTAssertNil(next.cachedFolderSample(for: album(10_001), directoryModified: 1))
        XCTAssertEqual(next.localSnapshot(for: root)?.items, media)
    }

    func testSampleArchiveWithoutAccessDatesRemainsReadable() throws {
        struct LegacySample: Encodable {
            var directoryModified: TimeInterval
            var items: [MediaItem]
        }
        let image = try XCTUnwrap(MediaEnumerator.scan(root).first { $0.url == photo })
        let sample = LegacySample(directoryModified: 100, items: [image])
        try FileManager.default.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        let archive = cacheRoot.appendingPathComponent("folder_samples.bin")
        try PropertyListEncoder().encode([root.standardizedFileURL.path: sample]).write(to: archive)
        let cache = DirectoryIndexCache(root: cacheRoot)
        XCTAssertEqual(cache.cachedFolderSample(for: root, directoryModified: 100), [image])
        XCTAssertNil(cache.cachedFolderSample(for: root, directoryModified: 200))
    }

    func testReenablingDiskKeepsEarlierFolderSamplesInMemoryOnly() {
        let index = DirectoryIndexCache(root: cacheRoot)
        let before = root.appendingPathComponent("before", isDirectory: true)
        let during = root.appendingPathComponent("during", isDirectory: true)
        let after = root.appendingPathComponent("after", isDirectory: true)
        let removed = root.appendingPathComponent("removed", isDirectory: true)
        index.storeFolderSample([], for: before, directoryModified: 1)
        XCTAssertTrue(index.setDiskPersistenceEnabled(false).succeeded)
        index.storeFolderSample([], for: during, directoryModified: 1)
        XCTAssertTrue(index.setDiskPersistenceEnabled(true).succeeded)
        index.storeFolderSample([], for: after, directoryModified: 1)
        // 删除第四个样本触发同步重写，无需依赖异步合并写入的延时。
        index.storeFolderSample([], for: removed, directoryModified: 1)
        XCTAssertTrue(index.purgeSubtree(of: removed).succeeded)
        let reopened = DirectoryIndexCache(root: cacheRoot)
        for folder in [before, during] {
            XCTAssertNotNil(index.cachedFolderSample(for: folder, directoryModified: 1))
            XCTAssertNil(reopened.cachedFolderSample(for: folder, directoryModified: 1))
        }
        XCTAssertNotNil(reopened.cachedFolderSample(for: after, directoryModified: 1))
    }

    func testDisabledCacheDrainsQueuedWritesAndReopensWithoutOldFiles() throws {
        let cache = ThumbnailCache(root: cacheRoot, byteLimit: 0)
        cache.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheRoot.path))
        XCTAssertTrue(cache.setByteLimit(8 * 1024 * 1024).succeeded)
        for edge in 128..<144 { cache.store(try entry(pixelSize: edge)) }

        // 故意不调 flush。切换操作的返回值就是 UI 应等待的完成信号。
        let removed = cache.setByteLimit(0)
        XCTAssertTrue(removed.succeeded, removed.failures.joined())
        XCTAssertEqual(removed.count, 16)
        XCTAssertGreaterThan(removed.bytes, 0)
        XCTAssertEqual(cache.currentByteLimit, 0)
        XCTAssertEqual(cache.entryCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.databasePath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.thumbsRoot.path))
        XCTAssertTrue(cache.setByteLimit(8 * 1024 * 1024).succeeded)
        cache.store(try entry(pixelSize: 256))
        cache.flush()
        XCTAssertEqual(cache.entryCount, 1)
        XCTAssertTrue(cache.contains(.init(url: photo, pixelSize: 256)))
    }

    func testApplyingSmallerLimitWaitsForAllBatchesAndKeepsNewest() throws {
        let cache = ThumbnailCache(root: cacheRoot)
        let image = try makeImage(64)
        let stamp = ThumbnailCache.stamp(of: photo)
        for edge in 1...80 {
            cache.store(.init(url: photo, pixelSize: edge, image: image,
                              stamp: stamp))
        }
        cache.flush()
        XCTAssertEqual(cache.entryCount, 80)
        let before = cache.allocatedBytes
        let limit = before / 8
        let result = cache.setByteLimit(limit)
        XCTAssertTrue(result.succeeded, result.failures.joined())
        XCTAssertEqual(result.count, 70)
        XCTAssertEqual(cache.entryCount, 10)
        XCTAssertEqual(cache.allocatedBytes, limit)
        XCTAssertEqual(result.bytes, before - limit)
        XCTAssertTrue(cache.contains(.init(url: photo, pixelSize: 80)))
    }

    func testInterruptedEvictionRollsBackAccountingAndCanBeRetried() throws {
        let cache = ThumbnailCache(root: cacheRoot)
        let original = try Data(contentsOf: photo)
        for edge in [80, 120, 160] { cache.store(try entry(pixelSize: edge)) }
        cache.flush()
        let bytes = cache.allocatedBytes
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(cache.databasePath, &db, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        let failSecond = "CREATE TRIGGER interrupt_cleanup BEFORE DELETE ON cached_images " +
            "WHEN (SELECT COUNT(*) FROM cached_images) = 2 BEGIN SELECT RAISE(ABORT, 'stop'); END"
        XCTAssertEqual(sqlite3_exec(db, failSecond, nil, nil, nil), SQLITE_OK)
        let failure = cache.setByteLimit(1)
        XCTAssertFalse(failure.succeeded)
        XCTAssertEqual(failure.count, 0)
        XCTAssertEqual(cache.entryCount, 3)
        XCTAssertEqual(cache.allocatedBytes, bytes)
        XCTAssertEqual(sqlite3_exec(db, "DROP TRIGGER interrupt_cleanup", nil, nil, nil), SQLITE_OK)
        XCTAssertTrue(cache.setByteLimit(1).succeeded)
        XCTAssertEqual(cache.entryCount, 0)
        XCTAssertEqual(cache.allocatedBytes, 0)
        XCTAssertEqual(try Data(contentsOf: photo), original)
    }

    func testOversizedCacheBlobIsRejectedBeforeLoadingAndCanBeRegenerated() throws {
        let cache = ThumbnailCache(root: cacheRoot)
        let picture = try entry(pixelSize: 128)
        let key = ThumbnailCache.Key(url: photo, pixelSize: 128)
        cache.store(picture)
        cache.flush()
        let paths = try XCTUnwrap(FileManager.default.enumerator(at: cache.thumbsRoot, includingPropertiesForKeys: nil))
        let url = try XCTUnwrap(paths.compactMap { $0 as? URL }.first { $0.pathExtension == "jpg" })
        let file = try FileHandle(forWritingTo: url)
        try file.truncate(atOffset: 512 * 1024 * 1024)
        try file.close()
        XCTAssertNil(cache.image(for: key))
        XCTAssertFalse(cache.contains(key))
        cache.store(picture)
        cache.flush()
        XCTAssertNotNil(cache.image(for: key))
    }

    func testSubtreeRowsMatchWhatIsClearedAndPreserveSiblings() throws {
        let cache = ThumbnailCache(root: cacheRoot)
        let indexes = DirectoryIndexCache(root: root.appendingPathComponent("Indexes"))
        let image = try makeImage(64)
        let names = ["A_%", "A_%/child", "A_%/child/leaf", "A_%2", "a_%", "Axy"]
        for name in names {
            let directory = root.appendingPathComponent(name, isDirectory: true)
            cache.store(.init(url: directory.appendingPathComponent("photo.jpg"), pixelSize: 64,
                              image: image, stamp: .init(size: 42, modified: 1)))
            indexes.store([], for: directory)
        }
        cache.flush()
        let parent = root.appendingPathComponent(names[0], isDirectory: true)
        let rows = cache.topLevelUsage()
        let row = try XCTUnwrap(rows.first { $0.path == parent.standardizedFileURL.path })
        XCTAssertEqual(rows.count, names.count)
        XCTAssertEqual(row.count, 3)
        XCTAssertEqual(cache.cachedSubtree(of: parent).bytes, row.bytes)
        let result = cache.purgeSubtree(of: parent)
        XCTAssertTrue(result.succeeded, result.failures.joined())
        XCTAssertEqual(result.count, row.count)
        XCTAssertEqual(result.bytes, row.bytes)
        XCTAssertEqual(cache.entryCount, 3)
        let dropped = indexes.purgeSubtree(of: parent)
        XCTAssertTrue(dropped.succeeded, dropped.failures.joined())
        XCTAssertEqual(dropped.count, 3, "一份清单在内存和磁盘中只统计一次")
        XCTAssertEqual(indexes.entryCount, 3)
        XCTAssertNil(indexes.localSnapshot(for: parent))
        let sibling = root.appendingPathComponent(names[3], isDirectory: true)
        XCTAssertNotNil(indexes.localSnapshot(for: sibling))
        indexes.invalidateDirectory(sibling)
        XCTAssertNil(indexes.localSnapshot(for: sibling))
        XCTAssertEqual(indexes.removeAll().count, 2)
        XCTAssertEqual(indexes.entryCount, 0)
        XCTAssertEqual(cache.purgeAll().count, 3)
        XCTAssertEqual(cache.entryCount, 0)
    }

    func testPersistenceFailureKeepsMemoryModeAndReportsError() throws {
        // 用普通文件占住缓存目录的位置，不依赖当前用户的文件权限。
        try Data("sentinel".utf8).write(to: cacheRoot)
        let cache = ThumbnailCache(root: cacheRoot, byteLimit: 0)
        let indexes = DirectoryIndexCache(root: cacheRoot, persistsToDisk: false)
        XCTAssertFalse(cache.setByteLimit(1_073_741_824).succeeded)
        XCTAssertEqual(cache.currentByteLimit, 0)
        XCTAssertFalse(indexes.setDiskPersistenceEnabled(true).succeeded)
        XCTAssertFalse(indexes.diskPersistenceEnabled)
        XCTAssertEqual(try Data(contentsOf: cacheRoot), Data("sentinel".utf8))
    }

    func testStoredMemoryBudgetIsTheTotalAcrossAllThumbnailPools() throws {
        let suite = "ThumbnailBudgetTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(ThumbnailMemoryBudget.choicesGiB, [0.5] + (1...16).map { Double($0) })
        for gib in ThumbnailMemoryBudget.choicesGiB {
            let live = ThumbnailMemoryBudget(totalGiB: gib)
            defaults.set(live.totalGiB, forKey: ThumbnailMemoryStore.memoryBudgetKey)
            let restored = ThumbnailMemoryStore.memoryBudget(defaults: defaults)
            XCTAssertEqual(restored.totalGiB, gib)
            XCTAssertEqual(restored.sharedBytes, live.sharedBytes)
            XCTAssertEqual(restored.sharedBytes + restored.gridBytes + restored.listBytes,
                           Int(gib * 1_073_741_824))
        }
        let smallest = ThumbnailMemoryBudget(totalGiB: 0.5)
        XCTAssertEqual(smallest.sharedBytes, 320 * 1_048_576)
        XCTAssertEqual(smallest.gridBytes, 160 * 1_048_576)
        XCTAssertEqual(smallest.listBytes, 32 * 1_048_576)
    }

    func testDynamicMemoryBudgetTracksPressureWithoutOverwritingManualChoices() throws {
        let suite = "DynamicBudgetTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = ThumbnailMemoryStore.memoryBudgetKey
        func budget(_ physicalGiB: UInt64, _ pressure: MemoryPressureLevel) -> Double {
            ThumbnailMemoryStore.memoryBudget(defaults: defaults,
                                              physicalMemory: physicalGiB * 1_073_741_824,
                                              pressure: pressure).totalGiB
        }
        XCTAssertNil(ThumbnailMemoryStore.manualMemoryGiB(defaults: defaults))
        XCTAssertEqual(budget(8, .normal), 1)
        XCTAssertEqual(budget(8, .warning), 0.5)
        XCTAssertEqual(budget(8, .critical), 0.5)
        XCTAssertEqual(budget(12, .warning), 1, "向下取整到可选档")
        XCTAssertEqual(budget(16, .normal), 4)
        XCTAssertEqual(budget(16, .warning), 2)
        XCTAssertEqual(budget(16, .critical), 0.5)
        XCTAssertEqual(budget(16, .normal), 4)
        XCTAssertEqual(budget(128, .normal), 16)
        XCTAssertEqual(budget(128, .warning), 8)
        XCTAssertNil(defaults.object(forKey: key))

        for oldChoice in [2, 4] {
            defaults.set(oldChoice, forKey: key)
            XCTAssertEqual(ThumbnailMemoryStore.manualMemoryGiB(defaults: defaults), Double(oldChoice))
            for level in [MemoryPressureLevel.normal, .warning, .critical, .normal] {
                XCTAssertEqual(budget(8, level), Double(oldChoice))
                XCTAssertEqual(defaults.integer(forKey: key), oldChoice)
            }
        }
    }
}
