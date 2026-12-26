import XCTest
import AppKit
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
                                    fileSize: stamp.size, modified: stamp.modified)
    }

    func testRoundTripSurvivesAFreshInstance() throws {
        let first = ThumbnailCache(root: cacheRoot)
        first.store(try entry(pixelSize: 384))
        XCTAssertTrue(first.flush(), "写盘必须能同步收尾")

        // 换一个实例，模拟"关掉应用再打开"。
        let second = ThumbnailCache(root: cacheRoot)
        let key = ThumbnailCache.Key(url: photo, pixelSize: 384)
        XCTAssertTrue(second.contains(key), "重启之后必须命中")

        let hit = try XCTUnwrap(second.image(for: key), "命中时必须交出像素")
        XCTAssertEqual(hit.image.width, 384, "取回的尺寸必须和存进去的一致")
        XCTAssertEqual(hit.image.height, 384)
        XCTAssertFalse(hit.isQuick, "整文件解码存进去的，取回来不该被当成快捷预览")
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
        XCTAssertNotEqual(before.modified, afterModified,
                          "改写之后 mtime 必须变（before=\(before.modified) after=\(afterModified)）")

        let rewrittenKey = ThumbnailCache.Key(url: photo, pixelSize: 384)
        XCTAssertNotEqual(before, rewrittenKey, "改写过的文件必须算出不同的键")
        XCTAssertFalse(cache.contains(rewrittenKey), "改写过的文件不得命中旧像素")
    }

    /// 快捷预览也要留：它是每次启动最先上屏的东西，取它同样要读一次文件。但必须记住它是
    /// 快捷预览，否则下一次启动会以为解码已经完成、不再升级，照片墙就一直是糊的。
    func testQuickPassIsCachedAndStillMarkedQuick() throws {
        let cache = ThumbnailCache(root: cacheRoot)
        let stamp = ThumbnailCache.stamp(of: photo)
        cache.store(ThumbnailCache.Entry(url: photo, pixelSize: 384, image: try makeImage(160),
                                         source: .embedded, fileSize: stamp.size,
                                         modified: stamp.modified))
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
                                             fileSize: stamp.size, modified: stamp.modified))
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
                              fileSize: stamp.size, modified: stamp.modified))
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

    func testSubtreeRowsMatchWhatIsClearedAndPreserveSiblings() throws {
        let cache = ThumbnailCache(root: cacheRoot)
        let indexes = DirectoryIndexCache(root: root.appendingPathComponent("Indexes"))
        let image = try makeImage(64)
        let names = ["A_%", "A_%/child", "A_%/child/leaf", "A_%2", "a_%", "Axy"]
        for name in names {
            let directory = root.appendingPathComponent(name, isDirectory: true)
            cache.store(.init(url: directory.appendingPathComponent("photo.jpg"), pixelSize: 64,
                              image: image, fileSize: 42, modified: 1))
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
