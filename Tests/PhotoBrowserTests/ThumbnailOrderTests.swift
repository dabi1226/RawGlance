import XCTest
import AppKit
@testable import PhotoBrowser
@testable import PhotoBrowserCore

/// 缩略图的解码顺序：**画面里的先解，余量后补**。
///
/// 现场：2500 张的目录里把视口拉到 50%，看到的第一张图却是从 45% 开始解出来的。原因是请求把
/// "可见范围"和"前后各一圈余量"合成一个连续区间交给管线，而管线严格按数组顺序解码——所以
/// 画面**上方**那圈余量排在了画面上第一张的前面。
///
/// 这些用例钉住：请求顺序必须以可见范围开头，余量跟在后面。排列方式不同（网格、瀑布流），
/// 可见范围本身也不同，但"可见优先"是一样的。
final class ThumbnailOrderTests: WallTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        let key = DirectoryIndexCache.freshnessKey
        let original = BrowserStorage.defaults.object(forKey: key)
        BrowserStorage.defaults.set(60, forKey: key)
        addTeardownBlock {
            if let original { BrowserStorage.defaults.set(original, forKey: key) }
            else { BrowserStorage.defaults.removeObject(forKey: key) }
        }
    }

    func testNetworkWallWarmsNeighborsAndFollowsScrollWithoutScanningTheWholeFolder() throws {
        let photos = try makeBigFolder(100)
        let albums = root.appendingPathComponent("Albums", isDirectory: true)
        try fm.createDirectory(at: albums, withIntermediateDirectories: false)
        for n in 0..<100 {
            try fm.createDirectory(at: albums.appendingPathComponent("Roll \(n)"), withIntermediateDirectories: false)
        }
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        window.setContentSize(NSSize(width: 1050, height: 610))
        window.orderBack(nil)
        let grid = browser.gridController
        let cache = DirectoryIndexCache.shared
        defer {
            window.orderOut(nil)
            _ = cache.purgeSubtree(of: root)
        }
        for folder in [albums, photos] {
            let files = try MediaEnumerator.scan(folder, volume: .network)
            cache.store(DirectoryIndexCache.prepareEntry(files, for: folder, volume: .network))
            browser.session.load(folder)
            window.layoutIfNeeded()
            XCTAssertEqual(browser.session.volume, .network)
            func warmed(_ index: Int) -> Bool {
                let item = browser.session.items[index]
                return item.isDirectory
                    ? cache.cachedFolderSample(for: item.url, directoryModified: item.modifiedInterval) != nil
                    : grid.thumbnail(at: index) != nil
            }
            let last = try XCTUnwrap(grid.visibleIndexes.last)
            XCTAssertTrue(spin { warmed(last + 1) }, "相邻一排应预读")
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))
            XCTAssertFalse(warmed(99), "不能从第一屏一直读到末尾")
            grid.scrollToOffsetForTesting(grid.collection.frame.height / 2)
            window.layoutIfNeeded()
            let middle = try XCTUnwrap(grid.visibleIndexes.first)
            XCTAssertGreaterThan(middle, last)
            XCTAssertTrue(spin { warmed(middle) })
            XCTAssertFalse(warmed(99))
        }
    }

    func testDecodeBudgetFollowsTheListingAcrossBothViewsWithoutAccessingANetwork() throws {
        let local = try MediaEnumerator.scan(library)
        let index = DirectoryIndexCache.shared
        let session = BrowserSession()
        let grid = MediaGridViewController(session: session)
        let list = MediaListViewController(session: session)
        _ = grid.view
        _ = list.view
        defer { index.invalidateDirectory(library) }
        for kind in [VolumeKind.network, .local, .network] {
            index.store(DirectoryIndexCache.prepareEntry(local, for: library, volume: kind))
            session.load(library)
            XCTAssertEqual(session.volume, kind)
            grid.updateFiles()
            list.updateFiles()
            let expected = kind == .network ? ThumbnailDecoder.networkReadBudget : ThumbnailDecoder.defaultReadBudget
            XCTAssertEqual(grid.thumbnails.readBudget, expected)
            XCTAssertEqual(list.thumbnails.readBudget, expected)
        }
        let quick = try XCTUnwrap(grid.thumbnails.cancellableQuickDecode)
        let jpeg = try XCTUnwrap(local.first { $0.kind == .image })
        XCTAssertNil(try quick(jpeg.url, 1536, jpeg.version, { true }), "照片墙不使用 JPG 的低清快图")
    }

    func testListPublishesAnEmbeddedPreviewWithoutLookingUpMissingOriginalDimensions() throws {
        let file = try XCTUnwrap(MediaEnumerator.scan(library).first { $0.kind == .image })
        let icon = try PreviewDecoder.decode(url: file.url, maxPixelSize: 160).image
        let list = ThumbnailPipeline(maxPixelSize: ThumbnailTier.small.pixels)
        list.targetPixelSize = 44
        list.configureMediaDecoding(volume: .network, tier: .small)
        // The camera icon is already large enough for the row. Only the
        // separate original file on disk could tell us the source width.
        list.cancellableQuickDecode = { _, _, _, _ in
            ThumbnailResult(image: icon, source: .embedded, bytesRead: 65536,
                            metadata: PhotoMetadata(camera: "Sample"))
        }
        var published: ThumbnailResult?
        list.onThumbnail = { _, tile in published = tile }
        defer { list.setPaused(true) }
        list.reset(items: [file])
        list.request(indices: [0])
        XCTAssertTrue(spin { published != nil })
        let row = try XCTUnwrap(published)
        XCTAssertTrue(row.image === icon)
        XCTAssertNil(row.sourceDimensions)
        XCTAssertEqual(row.metadata?.camera, "Sample")
        XCTAssertEqual(list.producedCount, 1)
        XCTAssertEqual(list.sourceDecodes, 1)
    }

    func testNetworkGridReadsLocalTilesBehindThreeBlockedOriginals() throws {
        let files = Array(try MediaEnumerator.scan(library).filter(\.isPhoto).prefix(5))
        let cache = ThumbnailCache(root: root.appendingPathComponent("blocked-wall"))
        defer { cache.closeTestDatabase() }
        let image = try PreviewDecoder.decode(url: files[3].url, maxPixelSize: 960).image
        cache.store(.init(url: files[3].url, pixelSize: 1536, image: image, stamp: files[3].version))
        cache.flush()
        try fm.removeItem(at: files[3].url)
        let grid = ThumbnailPipeline(maxPixelSize: 1536, diskCache: cache, upgradesThumbnails: true)
        grid.configureMediaDecoding(volume: .network, tier: .large)
        grid.maxConcurrentJobs = 3
        let gate = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var opened = [URL]()
        grid.cancellableBoundedDecode = { url, _, _, _ in
            lock.withLock { opened.append(url) }
            _ = gate.wait(timeout: .now() + 4)
            return ThumbnailResult(image: image, source: .full, bytesRead: 1)
        }
        defer { grid.setPaused(true); for _ in 0..<3 { gate.signal() } }
        grid.reset(items: files)
        grid.request(indices: [0, 1, 2])
        XCTAssertTrue(spin { lock.withLock { opened.count == 3 } })
        grid.request(indices: [0, 1, 2, 3, 4], visibleCount: 4)
        XCTAssertTrue(spin(seconds: 1) { grid.diskHits == 1 })
        XCTAssertEqual(grid.preview(at: 3)?.image.width, image.width)
        XCTAssertEqual(grid.bytesTransferred, 0)
        XCTAssertEqual(Set(lock.withLock { opened }), Set(files.prefix(3).map(\.url)))
    }

    func testNetworkGridCanSkipIntermediateDemandAndUpgradeAnEmbeddedDiskHit() throws {
        let files = Array(try MediaEnumerator.scan(library).filter(\.isPhoto).prefix(5))
        let cache = ThumbnailCache(root: root.appendingPathComponent("quick-wall"))
        defer { cache.closeTestDatabase() }
        let full = try PreviewDecoder.decode(url: files[3].url, maxPixelSize: 960).image
        let tiny = try PreviewDecoder.resize(image: full, maxPixelSize: 150).image
        cache.store(.init(url: files[3].url, pixelSize: 1536, image: tiny, source: .embedded, stamp: files[3].version))
        cache.flush()
        let grid = ThumbnailPipeline(maxPixelSize: 1536, diskCache: cache, upgradesThumbnails: true)
        grid.configureMediaDecoding(volume: .network, tier: .large)
        let lock = NSLock()
        var opened = [URL]()
        grid.cancellableBoundedDecode = { url, _, _, _ in
            lock.withLock { opened.append(url) }
            return ThumbnailResult(image: full, source: .full, bytesRead: 1)
        }
        defer { grid.setPaused(true) }
        grid.reset(items: files)
        grid.notifyUserInteraction()
        grid.request(indices: [0, 1])
        grid.request(indices: [3])
        XCTAssertTrue(spin { grid.preview(at: 3)?.image.width == full.width })
        XCTAssertEqual(grid.diskHits, 1)
        XCTAssertEqual(lock.withLock { opened }, [files[3].url])
        cache.flush()
        XCTAssertEqual(cache.image(for: .init(url: files[3].url, pixelSize: 1536, stamp: files[3].version))?.image.width,
                       full.width)
    }

    func testListReadsWallTilesWhileAllNetworkSlotsAreOccupiedAndNeverWritesSmallCopies() throws {
        let files = Array(try MediaEnumerator.scan(library, volume: .network).filter(\.isPhoto).prefix(4))
        let cache = ThumbnailCache(root: root.appendingPathComponent("row-cache"))
        defer { cache.closeTestDatabase() }
        let photo = try PreviewDecoder.decode(url: files[2].url, maxPixelSize: 1536).image
        let tiny = try PreviewDecoder.resize(image: photo, maxPixelSize: 240).image
        for (item, pixels) in zip(files.suffix(2), [photo, tiny]) {
            cache.store(.init(url: item.url, pixelSize: ThumbnailTier.large.pixels, image: pixels, stamp: item.version))
        }
        cache.flush()
        // A network lookup from either the cache or the display code would now fail.
        try fm.removeItem(at: files[2].url)
        try fm.removeItem(at: files[3].url)

        let list = ThumbnailPipeline(maxPixelSize: ThumbnailTier.small.pixels, diskCache: cache)
        list.configureMediaDecoding(volume: .network, tier: .small)
        let gate = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var started = [URL]()
        list.cancellableQuickDecode = nil
        list.cancellableBoundedDecode = { url, _, _, _ in
            lock.withLock { started.append(url) }
            _ = gate.wait(timeout: .now() + 5)
            return ThumbnailResult(image: tiny, source: .full, bytesRead: 1)
        }
        defer { list.setPaused(true); gate.signal(); gate.signal() }
        list.reset(items: files)
        list.request(indices: [0, 1])
        XCTAssertTrue(spin { lock.withLock { started.count == 2 } })
        list.request(indices: [0, 1, 2, 3])
        XCTAssertTrue(spin(seconds: 2) { list.diskHits == 2 })
        XCTAssertEqual(list.preview(at: 2)?.image.width, 512)
        XCTAssertEqual(list.preview(at: 3)?.image.width, 240)
        XCTAssertEqual(list.bytesTransferred, 0)
        XCTAssertEqual(Set(lock.withLock { started }), Set(files.prefix(2).map(\.url)))
        gate.signal(); gate.signal()
        XCTAssertTrue(spin { list.producedCount == 4 })
        cache.flush()
        XCTAssertEqual(cache.entryCount, 2)
        XCTAssertEqual(list.sourceDecodes, 2)
    }

    func testListRejectsStaleWallTileAndStillChecksVersionAfterReadingTheSource() throws {
        let item = try XCTUnwrap(MediaEnumerator.scan(library).first { $0.kind == .image })
        let cache = ThumbnailCache(root: root.appendingPathComponent("row-cache"))
        defer { cache.closeTestDatabase() }
        let old = try PreviewDecoder.decode(url: item.url, maxPixelSize: 1536)
        cache.store(.init(url: item.url, pixelSize: 1536, image: old.image, stamp: item.version))
        cache.flush()
        try writeJPEG(item.url, width: 336, height: 168, number: 5)
        let current = try XCTUnwrap(MediaEnumerator.scan(library).first { $0.url == item.url })
        XCTAssertNotEqual(current.version, item.version)
        let list = ThumbnailPipeline(maxPixelSize: 512, diskCache: cache)
        list.configureMediaDecoding(volume: .network, tier: .small)
        defer { list.setPaused(true) }
        list.reset(items: [current])
        list.request(indices: [0])
        XCTAssertTrue(spin { list.producedCount == 1 })
        XCTAssertEqual(list.diskHits, 0)
        XCTAssertEqual(list.preview(at: 0)?.image.width, 336)
        let read = try XCTUnwrap(list.cancellableQuickDecode)
        try writeJPEG(item.url, width: 552, height: 368, number: 9)
        XCTAssertThrowsError(try read(item.url, 512, current.version, { true }))
    }

    /// 造一个够长的目录，好让"拉到中间"有意义。
    private func makeBigFolder(_ count: Int) throws -> URL {
        let big = root.appendingPathComponent("OrderBig", isDirectory: true)
        try fm.createDirectory(at: big, withIntermediateDirectories: true)
        for index in 0..<count {
            try writeJPEG(big.appendingPathComponent(String(format: "p%04d.jpg", index)),
                          width: 400, height: 300)
        }
        return big
    }

    private func grid(_ browser: BrowserController) -> MediaGridViewController {
        browser.gridController
    }

    @MainActor
    func testResumingListDoesNotReactivatePreviousViewport() throws {
        let folder = try makeBigFolder(140)
        let files = try MediaEnumerator.scan(folder, volume: .network)
        let cache = DirectoryIndexCache.shared
        cache.store(DirectoryIndexCache.prepareEntry(files, for: folder, volume: .network))
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        let list = browser.listController, pipeline = list.thumbnails
        defer {
            browser.stopMediaTasks()
            window.orderOut(nil)
            _ = cache.purgeSubtree(of: root)
        }
        window.setContentSize(NSSize(width: 1140, height: 640))
        window.orderBack(nil)
        browser.switchMode(.list)
        browser.session.load(folder)
        window.layoutIfNeeded()
        list.requestVisibleThumbnails()
        XCTAssertTrue(pipeline.wantedIndicesForTesting.contains(0))
        list.setLoadingAllowed(false)
        list.scrollToOffsetForTesting(list.table.rect(ofRow: 90).minY + list.topScrollOffsetForTesting)
        var requested = Set<Int>()
        pipeline.requestedPixelSize = { index in
            requested.insert(index)
            return ThumbnailTier.small.pixels
        }
        list.setLoadingAllowed(true)
        XCTAssertTrue(requested.contains(90))
        XCTAssertFalse(requested.contains(0), "恢复列表时不应先唤醒原来的第一页")
        XCTAssertEqual(pipeline.wantedIndicesForTesting.first, 90)
    }

    @MainActor
    func testListStartsAtExposedRowAndKeepsPartlyVisibleEdges() throws {
        let folder = try makeBigFolder(130)
        let files = try MediaEnumerator.scan(folder, volume: .network)
        let cache = DirectoryIndexCache.shared
        cache.store(DirectoryIndexCache.prepareEntry(files, for: folder, volume: .network))
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        let list = browser.listController, table = list.table
        defer {
            browser.stopMediaTasks()
            window.orderOut(nil)
            _ = cache.purgeSubtree(of: root)
        }
        window.setContentSize(NSSize(width: 1140, height: 670))
        window.orderBack(nil)
        browser.switchMode(.list)
        browser.session.load(folder)
        window.layoutIfNeeded()
        let clip = try XCTUnwrap(table.enclosingScrollView?.contentView)
        XCTAssertGreaterThan(clip.contentInsets.top, 0)
        XCTAssertEqual(table.numberOfRows, files.count)
        let row = table.rect(ofRow: 67)
        for y in [row.minY, row.midY, row.maxY + 1] {
            list.scrollToOffsetForTesting(y + list.topScrollOffsetForTesting)
            list.requestVisibleThumbnails()
            let wanted = list.thumbnails.wantedIndicesForTesting
            let first = y < row.maxY ? 67 : 68
            let last = table.row(at: NSPoint(x: row.midX, y: clip.bounds.maxY - 0.5))
            XCTAssertGreaterThan(last, first)
            XCTAssertEqual(wanted.first, first, "表头后的行不能排在用户眼前的行之前")
            XCTAssertTrue(wanted.contains(last), "下方只露出一部分的行也应得到缩略图")
            XCTAssertFalse(wanted.contains(first - 1), "滚动中不应为被遮住的行读原件")
        }
    }

    func testGridAsksForTheVisibleCellsBeforeTheMargin() throws {
        let big = try makeBigFolder(300)
        let browser = BrowserController()
        browser.showWindow(nil)
        defer { browser.window?.orderOut(nil) }
        browser.switchMode(.grid)
        browser.open(big)
        XCTAssertTrue(spin(seconds: 60) { !browser.scanning && browser.session.items.count == 300 },
                      "夹具必须先枚举完")
        browser.window?.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(1))

        // 拉到中间：要让视口真的停在中段。
        let collection = grid(browser).collection
        let limit = max(0, collection.frame.height - collection.visibleRect.height)
        XCTAssertGreaterThan(limit, 100, "三百个条目必须能滚起来")
        grid(browser).scrollToOffsetForTesting(limit / 2)
        browser.window?.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))

        let visible = grid(browser).visibleIndexesForTesting
        XCTAssertFalse(visible.isEmpty, "滚到中间后必须有可见格子")
        XCTAssertGreaterThan(visible.first ?? 0, 0, "前置条件：视口确实停在中段")

        // 滚动引起的是异步重排：等到请求顺序真的以可见首格开头再看，否则读到的是滚动前那份。
        let expected = try XCTUnwrap(visible.first)
        _ = spin(seconds: 5) {
            grid(browser).thumbnails.wantedIndicesForTesting.first == expected
        }
        let wanted = grid(browser).thumbnails.wantedIndicesForTesting
        XCTAssertFalse(wanted.isEmpty, "必须已经排出解码顺序")
        XCTAssertEqual(wanted.first, visible.first,
                       "下一个要解的必须是画面里的第一格（顺序开头=\(wanted.prefix(6))，"
                       + "可见首格=\(visible.first ?? -1)）")

        // 可见范围整体必须排在余量前面：不能出现"顺序里第一个可见格之前还夹着别的格子"。
        let firstVisiblePosition = wanted.firstIndex(of: visible.first ?? -1) ?? -1
        let ahead = wanted.prefix(max(0, firstVisiblePosition)).filter { $0 < (visible.first ?? 0) }
        XCTAssertTrue(ahead.isEmpty,
                      "画面首格之前不该有更靠前的余量格子：\(ahead.prefix(6))")
    }

    func testGridAsksForTheVisibleCellsInReadingOrder() throws {
        let big = try makeBigFolder(300)
        let browser = BrowserController()
        browser.showWindow(nil)
        defer { browser.window?.orderOut(nil) }
        browser.switchMode(.grid)
        browser.open(big)
        XCTAssertTrue(spin(seconds: 60) { !browser.scanning && browser.session.items.count == 300 },
                      "夹具必须先枚举完")
        browser.window?.setContentSize(NSSize(width: 1200, height: 800))
        browser.window?.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))

        let gallery = grid(browser)
        let collection = gallery.collection
        let limit = max(0, collection.frame.height - collection.visibleRect.height)
        XCTAssertGreaterThan(limit, 500, "三百个条目必须能滚起来")
        gallery.scrollToOffsetForTesting(limit / 2)
        browser.window?.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))

        let visible = gallery.visibleIndexesForTesting
        XCTAssertFalse(visible.isEmpty)
        XCTAssertEqual(visible, visible.sorted(), "可见格子必须按阅读顺序排好")
        XCTAssertGreaterThan(visible.first ?? 0, 0, "前置条件：视口确实停在中段")

        let wanted = gallery.thumbnails.wantedIndicesForTesting
        XCTAssertFalse(wanted.isEmpty)
        XCTAssertEqual(Array(wanted.prefix(visible.count)), visible,
                       "可见的格子必须整体排在解码顺序的最前面"
                       + "（顺序开头=\(wanted.prefix(5))，可见=\(visible.prefix(5))）")
    }

}

/// 状态栏那行"当前选中的文件名"必须在每个界面都会变。
///
/// 现场：只有大图模式会更新它——那行字只有 `SinglePhotoViewController.reportStatus()` 在写，
/// 网格、列表、瀑布流里选中图片时它一直停在切模式前的那句话上。
final class SelectionLabelTests: WallTestCase {

    private func makeBrowser(mode: ViewMode) throws -> BrowserController {
        let browser = BrowserController()
        browser.showWindow(nil)
        if mode != .single { browser.switchMode(mode) }
        browser.open(library)
        XCTAssertTrue(spin { !browser.scanning && browser.session.items.count >= 12 },
                      "夹具目录必须先枚举完成")
        XCTAssertTrue(browser.session.selection.isEmpty)
        if mode == .single {
            browser.session.selectFirst()
            browser.openSelection()
        }
        XCTAssertEqual(browser.viewModeForTesting, "\(mode)")
        browser.window?.contentView?.layoutSubtreeIfNeeded()
        return browser
    }

    func testSelectionNameFollowsEveryMode() throws {
        for mode in ViewMode.allCases {
            let browser = try makeBrowser(mode: mode)
            defer { browser.window?.orderOut(nil) }

            let photo = try XCTUnwrap(browser.session.items.indices.first {
                browser.session.item(at: $0)?.isDisplayable == true
            }, "夹具里必须有可显示的照片")

            browser.session.select(index: photo)
            XCTAssertTrue(spin(seconds: 3) {
                browser.selectionLabelText.contains(browser.session.items[photo].name)
            }, "\(mode) 里选中第一张照片后，状态栏必须显示它的名字"
               + "（当前「\(browser.selectionLabelText)」）")

            // 换一张，名字必须跟着换——这才是"对不上"的那半。
            let other = try XCTUnwrap(browser.session.items.indices.first {
                $0 != photo && browser.session.item(at: $0)?.isDisplayable == true
            }, "夹具里必须有第二张照片")
            browser.session.select(index: other)
            XCTAssertTrue(spin(seconds: 3) {
                browser.selectionLabelText.contains(browser.session.items[other].name)
            }, "\(mode) 里换一张后，名字必须跟着换"
               + "（当前「\(browser.selectionLabelText)」，期望含 \(browser.session.items[other].name)）")
        }
    }
}

/// Model a filesystem call that cannot observe cancellation until it returns.
/// The fake reader never touches the user's mounts.
final class NetworkRowSchedulingTests: WallTestCase {
    private final class Reads {
        private let lock = NSLock()
        private let gate = DispatchSemaphore(value: 0)
        private var requests = [Int]()
        private var active = 0
        private var peak = 0
        var started: [Int] { lock.withLock { requests } }
        var concurrentPeak: Int { lock.withLock { peak } }
        var outstanding: Int { lock.withLock { active } }

        func begin(_ i: Int, held: Bool) {
            lock.withLock {
                requests.append(i)
                active += 1
                peak = max(peak, active)
            }
            if held { _ = gate.wait(timeout: .now() + 6) }
            lock.withLock { active -= 1 }
        }

        func release() { for _ in 0..<8 { gate.signal() } }
    }

    private func rows(holding: Range<Int>, mixed: Bool = true) throws -> (ThumbnailPipeline, Reads) {
        let photo = try PreviewDecoder.decode(url: library.appendingPathComponent("Photo1.jpg"), maxPixelSize: 160)
        let list = ThumbnailPipeline(maxPixelSize: ThumbnailTier.small.pixels)
        let calls = Reads()
        let now = Date()
        let items = (0..<64).map { i -> MediaItem in
            let raw = mixed && i.isMultiple(of: 2)
            let name = "\(i)." + (raw ? "dng" : "JPG")
            return MediaItem(url: root.appendingPathComponent(name, isDirectory: false), name: name,
                             kind: raw ? .raw : .image, isDirectory: false,
                             size: 4096, modified: now, created: now, fileID: 0)
        }
        list.configureMediaDecoding(volume: .network, tier: .small)
        list.cancellableQuickDecode = nil
        list.cancellableBoundedDecode = { url, _, _, isNeeded in
            let index = Int(url.deletingPathExtension().lastPathComponent)!
            calls.begin(index, held: holding.contains(index))
            guard isNeeded() else { throw CancellationError() }
            return ThumbnailResult(image: photo.image, source: .full, bytesRead: 1)
        }
        list.reset(items: items)
        return (list, calls)
    }

    func testVisibleRawRowsUseBothSlotsBeforeAnyMarginJPEG() throws {
        let (list, calls) = try rows(holding: 0..<8)
        defer { list.setPaused(true); calls.release() }
        list.request(indices: [0, 2, 4, 1, 3], visibleCount: 3)
        XCTAssertTrue(spin { calls.outstanding >= 2 })
        XCTAssertEqual(Set(calls.started), [0, 2])
        XCTAssertTrue(spin(seconds: 2) { calls.outstanding >= 3 })
        XCTAssertEqual(Set(calls.started), [0, 2, 4])
        calls.release()
        XCTAssertTrue(spin { list.producedCount == 5 })
        XCTAssertEqual(calls.started.count, 5)
    }

    func testVisibleJPEGStillGetsPriorityOverASecondRaw() throws {
        let (list, calls) = try rows(holding: 0..<8)
        defer { list.setPaused(true); calls.release() }
        list.request(indices: [0, 2, 4, 1, 3], visibleCount: 4)
        XCTAssertTrue(spin { calls.outstanding >= 2 })
        XCTAssertEqual(Set(calls.started), [0, 1])
    }

    func testTwoSlowCurrentRowsDoNotBlockTheRestOrStartOffscreenReads() throws {
        let (list, calls) = try rows(holding: 0..<2)
        defer { list.setPaused(true); calls.release() }
        var ready = [Int]()
        list.onReady = { ready.append($0) }
        list.request(indices: Array(0..<14), visibleCount: 12)
        XCTAssertTrue(spin(seconds: 2) { Set(ready) == Set(2..<12) })
        XCTAssertEqual(calls.outstanding, 2)
        XCTAssertEqual(Set(calls.started), Set(0..<12))
        XCTAssertNil(list.preview(at: 0))
        XCTAssertNil(list.preview(at: 1))
        calls.release()
        XCTAssertTrue(spin { ready.count == 14 })
        XCTAssertEqual(Set(ready), Set(0..<14))
        XCTAssertEqual(calls.started.count, 14)
    }

    func testStalledListBoundsOutstandingReadsAndKeepsOneForTheLatestViewport() throws {
        let (list, calls) = try rows(holding: 0..<20, mixed: false)
        defer { list.setPaused(true); calls.release() }
        var ready = [Int]()
        list.onReady = { ready.append($0) }
        list.request(indices: Array(0..<20))
        XCTAssertTrue(spin(seconds: 2) { calls.outstanding == 4 })
        RunLoop.main.run(until: Date().addingTimeInterval(0.32))
        XCTAssertEqual(calls.started.count, 4, "Do not keep adding slots as the share slows down")
        list.notifyUserInteraction()
        list.request(indices: Array(30..<40))
        XCTAssertTrue(spin(seconds: 2) { Set(ready) == Set(30..<40) })
        XCTAssertEqual(calls.concurrentPeak, 5)
        calls.release()
        XCTAssertTrue(spin { calls.outstanding == 0 })
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(list.producedCount, 10)
        XCTAssertNil(list.preview(at: 0))
        XCTAssertEqual(Set(ready), Set(30..<40))
    }

    func testFastJumpsOnlyOpenTheLandingRowsAndPauseCancelsTheWakeup() throws {
        let (list, calls) = try rows(holding: 0..<0)
        defer { list.setPaused(true) }
        for i in [0, 10, 20, 30] {
            list.notifyUserInteraction()
            list.request(indices: Array(i..<(i + 8)), visibleCount: 5)
            XCTAssertEqual(list.wantedIndicesForTesting, Array(i..<(i + 5)))
        }
        XCTAssertTrue(spin { list.preview(at: 37) != nil })
        XCTAssertEqual(calls.started.sorted(), Array(30..<38))
        list.notifyUserInteraction()
        list.request(indices: Array(40..<45))
        list.setPaused(true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(calls.started.sorted(), Array(30..<38))
        XCTAssertNil(list.preview(at: 40))
    }

    func testNoTemporaryConcurrencyIncreaseUnderMemoryPressure() throws {
        let (list, calls) = try rows(holding: 0..<20, mixed: false)
        defer { list.setPaused(true); calls.release() }
        list.setMemoryPressure(.critical)
        list.request(indices: Array(0..<8))
        XCTAssertTrue(spin { calls.outstanding == 1 })
        list.request(indices: Array(20..<25))
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))
        XCTAssertEqual(calls.started, [0])
        calls.release()
        XCTAssertTrue(spin { list.producedCount == 5 })
        XCTAssertEqual(calls.concurrentPeak, 1)
    }
}
