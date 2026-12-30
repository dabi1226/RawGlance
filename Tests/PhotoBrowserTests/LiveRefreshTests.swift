import XCTest
import AppKit
import CoreServices
@testable import PhotoBrowser
@testable import PhotoBrowserCore

/// 外部变化要不要自己出现：内核推事件、应用只重读**当前这一层**，加上挂载/卸载通知照顾侧栏。
///
/// 这些用例钉的是"不轮询、不扫整棵库"的前提：监听只在当前目录上，子目录深处的变化不触发重读；
/// 知道目录变了时必须绕开保鲜期，否则刚拷进来的照片要等窗口过期才出现。
final class LiveRefreshTests: WallTestCase {

    private func makeFolder(_ name: String) throws -> URL {
        let folder = root.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @MainActor
    func testBulkUpdatesLimitMotionWithoutTruncatingTheListOrLosingSelection() throws {
        var delta = BrowserSession.FileChange(oldCount: 500, removed: IndexSet(integersIn: 0..<50),
                                               inserted: IndexSet(integersIn: 60..<110))
        XCTAssertTrue(delta.canAnimate)
        delta.updated.insert(300)
        XCTAssertFalse(delta.canAnimate)
        let dir = try makeFolder("batch")
        for i in 0..<300 { try Data().write(to: dir.appendingPathComponent("B\(i).txt")) }
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        defer { window.orderOut(nil) }
        window.setContentSize(CGSize(width: 1050, height: 680))
        window.orderBack(nil)
        browser.switchMode(.list)
        browser.open(dir)
        let list = browser.listController, session = browser.session
        XCTAssertTrue(spin { !session.isLoading && list.table.numberOfRows == 300 })
        window.layoutIfNeeded()
        // The inset table style leaves a margin after the last row.
        let margin = list.table.frame.height - list.table.rect(ofRow: 299).maxY
        XCTAssertGreaterThanOrEqual(margin, 0)
        list.scrollToOffsetForTesting(2000)
        let offset = list.scrollOffsetForTesting
        session.select(index: 90)
        let original = try XCTUnwrap(session.current)
        let existing = try XCTUnwrap(list.table.rowView(atRow: 90, makeIfNecessary: false))
        let column = list.table.column(withIdentifier: NSUserInterfaceItemIdentifier("\(SortKey.name.rawValue)"))
        let added = (0..<250).map { dir.appendingPathComponent("A\($0).txt", isDirectory: false) }
        for insert in [true, false] {
            for url in added {
                if insert { try Data().write(to: url) } else { try fm.removeItem(at: url) }
            }
            session.reloadFromDisk()
            let expected = insert ? 550 : 300
            XCTAssertTrue(spin { !session.isLoading && list.table.numberOfRows == expected })
            for _ in 0..<6 {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                XCTAssertEqual(session.current, original)
                XCTAssertEqual(list.table.selectedRowIndexes, session.selection)
                XCTAssertEqual(list.scrollOffsetForTesting, offset, accuracy: 0.5)
                XCTAssertEqual(list.table.rect(ofRow: expected - 1).maxY + margin, list.table.frame.height, accuracy: 1)
                let row = try XCTUnwrap(list.table.rowView(atRow: 90, makeIfNecessary: false))
                if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                    XCTAssertTrue(row === existing, "大批量变化应保留屏上行")
                }
                let cell = try XCTUnwrap(row.view(atColumn: column) as? NSTableCellView)
                XCTAssertEqual(cell.textField?.stringValue, session.item(at: 90)?.name)
                if let layer = row.layer, let visible = layer.presentation() {
                    XCTAssertEqual(layer.position.y, visible.position.y, accuracy: 0.5)
                }
            }
        }
    }

    func testOnlyCompletedSameDirectoryFileChangesProduceBatches() throws {
        let s = BrowserSession()
        let dir = try makeFolder("changes")
        let a = dir.appendingPathComponent("A.txt")
        let b = dir.appendingPathComponent("B.txt")
        let c = dir.appendingPathComponent("C.txt")
        let d = dir.appendingPathComponent("D.txt")
        var changes: [BrowserSession.FileChange] = []
        s.onWillChangeFiles = { changes.append($0) }
        s.load(dir)
        XCTAssertTrue(spin { !s.isLoading })
        XCTAssertTrue(changes.isEmpty)
        try Data([1]).write(to: a)
        try Data([2]).write(to: b)
        try Data([3]).write(to: c)
        s.directoryDidChange()
        XCTAssertTrue(spin { s.items.count == 3 && !s.isLoading })
        XCTAssertEqual(changes.count, 1)
        XCTAssertEqual(changes.first?.inserted, IndexSet(integersIn: 0..<3))
        s.select(b)
        try fm.removeItem(at: a)
        try Data([4]).write(to: d)
        try Data([5, 6]).write(to: c, options: .atomic)
        s.directoryDidChange()
        XCTAssertTrue(spin { !s.isLoading && s.currentURL == b && s.items.map(\.url) == [b, c, d] })
        XCTAssertEqual(changes.count, 2)
        let mixed = try XCTUnwrap(changes.last)
        XCTAssertEqual(mixed.removed, IndexSet(integer: 0))
        XCTAssertEqual(mixed.inserted, IndexSet(integer: 2))
        XCTAssertEqual(mixed.updated, IndexSet(integer: 1))
        s.setSort(key: .name, ascending: false)
        s.searchText = "B."
        s.searchText = ""
        s.reloadFromDisk()
        XCTAssertTrue(spin { !s.isLoading })
        XCTAssertEqual(changes.count, 2, "排序、筛选、重复通知都不能伪装成文件增删")
        try fm.removeItem(at: b)
        s.directoryDidChange()
        XCTAssertTrue(spin { !s.isLoading && s.selection.isEmpty })
        XCTAssertEqual(changes.last?.removed, IndexSet(integer: 2))
        s.load(library)
        XCTAssertTrue(spin { !s.isLoading })
        XCTAssertEqual(changes.count, 3, "跨目录不能让旧文件飞进新目录")
        s.load(dir)
        XCTAssertTrue(spin { !s.isLoading })
        try fm.removeItem(at: dir)
        s.directoryDidChange()
        XCTAssertTrue(spin { !s.isLoading && s.loadError != nil })
        XCTAssertEqual(changes.count, 3, "目录不可用不能当作全部删除")
    }

    @MainActor
    func testExternalListInsertionAndRemovalAnimateRowsAndKeepLastRowReachable() throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        let dir = try makeFolder("list")
        for n in 1...50 {
            try Data([UInt8(n)]).write(to: dir.appendingPathComponent("Photo\(n).txt"))
        }
        let browser = BrowserController()
        let w = try XCTUnwrap(browser.window)
        defer { w.orderOut(nil) }
        w.setContentSize(NSSize(width: 1030, height: 650))
        browser.showWindow(nil)
        browser.switchMode(.list)
        browser.open(dir)
        let s = browser.session, list = browser.listController, table = list.table
        XCTAssertTrue(spin { !s.isLoading && s.items.count == 50 })
        w.layoutIfNeeded()
        s.select(index: 4)
        let selected = try XCTUnwrap(s.currentURL)
        let offset = list.scrollOffsetForTesting
        let originalRow = try XCTUnwrap(table.rowView(atRow: 4, makeIfNecessary: true))
        let initialHeight = table.frame.height
        let file = dir.appendingPathComponent("A.txt")
        for adding in [true, false] {
            if adding { try Data([8]).write(to: file) }
            else { try fm.removeItem(at: file) }
            let count = adding ? 51 : 50
            XCTAssertTrue(spin(seconds: 6) { !s.isLoading && table.numberOfRows == count })
            let row = try XCTUnwrap(table.rowView(atRow: adding ? 5 : 4, makeIfNecessary: false))
            XCTAssertTrue(row === originalRow, "未改动的行不应拆掉后再创建")
            XCTAssertEqual(s.currentURL, selected)
            XCTAssertEqual(table.selectedRowIndexes, s.selection)
            var travel = [CGFloat]()
            let deadline = CACurrentMediaTime() + 0.36
            while CACurrentMediaTime() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.008))
                XCTAssertEqual(list.scrollOffsetForTesting, offset, accuracy: 0.5)
                if let layer = row.layer, let shown = layer.presentation() {
                    let dy = (shown.position.y - layer.position.y) * (adding ? -1 : 1)
                    if dy > 0.25 && dy < table.rowHeight - 0.25 { travel.append(dy) }
                }
            }
            XCTAssertGreaterThan(travel.count, 1, "实际行必须连续滑动")
            XCTAssertTrue(zip(travel, travel.dropFirst()).allSatisfy { $0 + 0.6 >= $1 })
            XCTAssertEqual(table.frame.height, initialHeight + (adding ? table.rowHeight : 0), accuracy: 1)
            XCTAssertGreaterThanOrEqual(table.frame.height, table.rect(ofRow: count - 1).maxY)
        }
        for i in 0..<6 { try Data([9]).write(to: dir.appendingPathComponent("New\(i).txt")) }
        browser.reloadFolder()
        XCTAssertTrue(spin { !s.isLoading && table.numberOfRows == 56 })
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))
        list.scrollToOffsetForTesting(100_000)
        w.layoutIfNeeded()
        XCTAssertTrue(table.visibleRect.contains(NSPoint(x: 100, y: table.rect(ofRow: 55).midY)))
        XCTAssertEqual(s.currentURL, selected)
    }

    func testNetworkThumbnailRecoveryFollowsTheNewViewport() throws {
        let items = try MediaEnumerator.scan(library).filter(\.isPhoto)
        let pixel = try PreviewDecoder.decode(url: items[0].url, maxPixelSize: 100)
        let pipeline = ThumbnailPipeline(maxPixelSize: 100)
        pipeline.configureMediaDecoding(volume: .network, tier: .large)
        let lock = NSLock()
        var attempts: [URL: Int] = [:]
        pipeline.cancellableBoundedDecode = { url, _, _, _ in
            let attempt = lock.withLock { attempts[url, default: 0] += 1; return attempts[url]! }
            if url != items[2].url, attempt == 1 { throw POSIXError(.EIO) }
            return ThumbnailResult(image: pixel.image, source: .full, bytesRead: 100,
                                   sourceDimensions: (1200, 800), metadata: PhotoMetadata(inspected: true))
        }
        var reported = Set<URL>()
        pipeline.onNetworkReadFailure = { url, error in
            XCTAssertEqual((error as NSError).code, Int(EIO))
            reported.insert(url)
        }
        pipeline.reset(items: items)
        pipeline.request(indices: [0, 1, 2])
        XCTAssertTrue(spin { reported.count == 2 && pipeline.preview(at: 2) != nil })
        pipeline.request(indices: [1, 2])
        pipeline.retryNetworkFailures(reported)
        XCTAssertTrue(spin { pipeline.preview(at: 1) != nil })
        XCTAssertEqual(lock.withLock { attempts[items[0].url] }, 1, "不重读滚出视口的文件")
        XCTAssertEqual(lock.withLock { attempts[items[2].url] }, 1, "成功的格子无需重建")
        pipeline.request(indices: [0])
        XCTAssertTrue(spin { pipeline.preview(at: 0) != nil })
        XCTAssertEqual(lock.withLock { attempts[items[0].url] }, 2)
    }

    func testMissingShareWaitsForItsMountAndRejectsStaleSelection() throws {
        let session = BrowserSession()
        let path = library.browsingPath
        var mounted = [path]
        session.mountedNetworkPaths = { mounted }
        session.load(library)
        XCTAssertTrue(spin { !session.isLoading })
        session.selectFirst()
        XCTAssertNotNil(session.current)
        mounted = [path + "-other"]
        // The underlying folder still exists. It must not be mistaken for the share.
        session.refresh(trustingCache: false)
        XCTAssertTrue(session.waitingForNetworkMount)
        XCTAssertTrue(session.items.isEmpty)
        XCTAssertTrue(session.selection.isEmpty)
        XCTAssertNotNil(session.loadError)
        session.suspendBrowsing()
        mounted = [path]
        session.resumeBrowsing()
        XCTAssertTrue(spin { !session.isLoading && !session.items.isEmpty })
        XCTAssertFalse(session.waitingForNetworkMount)
        XCTAssertNil(session.loadError)
        XCTAssertTrue(session.selection.isEmpty)
    }

    func testShareCanReturnWithoutMountNotification() throws {
        let session = BrowserSession()
        var mounted = [try XCTUnwrap(library).path]
        session.mountedNetworkPaths = { mounted }
        session.load(library)
        XCTAssertTrue(spin { !session.isLoading })
        mounted = []
        session.refresh()
        XCTAssertTrue(session.waitingForNetworkMount)
        mounted = [library.path]
        XCTAssertTrue(spin(seconds: 4) { !session.waitingForNetworkMount && !session.isLoading && !session.items.isEmpty })
    }

    @MainActor
    func testReturnedShareClearsOfflineStatusWhenTheWallRecoversAutomatically() throws {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        var mounted = [library.browsingPath]
        browser.session.mountedNetworkPaths = { mounted }
        browser.switchMode(.grid)
        browser.open(library)
        XCTAssertTrue(spin { !browser.scanning && !browser.session.items.isEmpty })
        let photo = try XCTUnwrap(browser.session.items.first(where: \.isPhoto))
        mounted = []
        browser.session.refresh(trustingCache: false)
        let disconnected = L("网络共享已断开，请在访达中重新连接。")
        XCTAssertEqual(browser.statusTextForTesting, disconnected)
        // The empty-state heading uses the same text. Only the status label repeats it in a tooltip.
        func findLabel(in view: NSView) -> NSTextField? {
            if let label = view as? NSTextField, label.stringValue == disconnected,
               label.toolTip == disconnected { return label }
            for child in view.subviews {
                if let label = findLabel(in: child) { return label }
            }
            return nil
        }
        let label = try XCTUnwrap(findLabel(in: XCTUnwrap(window.contentView)))
        XCTAssertFalse(label.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(label.textColor, .systemRed)
        mounted = [library.browsingPath]
        // No manual refresh or mount notification. Let the recovery timer do the work.
        XCTAssertTrue(spin(seconds: 5) {
            guard !browser.scanning, !browser.session.waitingForNetworkMount,
                  let index = browser.session.index(of: photo.url) else { return false }
            return browser.gridController.thumbnail(at: index) != nil
        })
        XCTAssertNil(browser.session.loadError)
        XCTAssertTrue(browser.statusTextForTesting.isEmpty)
        XCTAssertTrue(label.isHidden)
        XCTAssertNil(label.toolTip)
    }

    func testSuccessfulRescanOfAnEmptyDirectoryClearsOnlyItsOwnError() throws {
        let browser = BrowserController()
        let folder = root.appendingPathComponent("Returning", isDirectory: true)
        browser.open(folder)
        XCTAssertTrue(spin { !browser.scanning && browser.session.loadError != nil })
        XCTAssertTrue(browser.statusTextForTesting.hasPrefix(L("目录不可用：")))
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        browser.reloadFolder()
        XCTAssertTrue(spin { !browser.scanning && browser.session.loadError == nil })
        XCTAssertTrue(browser.session.items.isEmpty)
        XCTAssertTrue(browser.statusTextForTesting.isEmpty)

        browser.reloadFolder()
        let failure = L("原位置已被占用，未覆盖任何文件")
        browser.session.onStatus?(failure, .error)
        XCTAssertTrue(spin { !browser.scanning })
        XCTAssertEqual(browser.statusTextForTesting, failure)
    }

    func testOnlyLocalNavigationCanBorrowASlotFromAStalledShare() {
        let share = "/Volumes/Archive"
        let remote = URL(fileURLWithPath: share, isDirectory: true)
        let next = remote.appendingPathComponent("Next", isDirectory: true)
        let local = URL(fileURLWithPath: share + "-local", isDirectory: true)
        let waiting = [remote, next]
        XCTAssertTrue(BrowserSession.canStartScan(local, active: waiting, networkMounts: [share]))
        XCTAssertFalse(BrowserSession.canStartScan(next, active: waiting, networkMounts: [share]))
        XCTAssertFalse(BrowserSession.canStartScan(local, active: waiting + [local], networkMounts: [share]))
        XCTAssertFalse(BrowserSession.canStartScan(local, active: waiting, networkMounts: []))
    }

    func testManualReloadDoesNotUseTheDirectoryUnderADetachedShare() throws {
        let browser = BrowserController(commandWindow: { nil })
        var mounts = [try XCTUnwrap(library).path]
        browser.session.mountedNetworkPaths = { mounts }
        browser.open(library)
        XCTAssertTrue(spin { !browser.scanning && browser.session.totalUnfilteredCount > 0 })
        mounts = []
        browser.reloadFolder()
        XCTAssertTrue(browser.session.waitingForNetworkMount)
        XCTAssertFalse(browser.canAcceptFileDrop)
        XCTAssertEqual(browser.session.totalUnfilteredCount, 0)
        browser.reloadFolder()
        XCTAssertTrue(browser.session.waitingForNetworkMount)
        XCTAssertFalse(browser.scanning)
        XCTAssertEqual(browser.statusTextForTesting, L("网络共享已断开，请在访达中重新连接。"))
        mounts = [library.path]
        browser.reloadFolder()
        XCTAssertTrue(spin { !browser.scanning && browser.session.totalUnfilteredCount > 0 })
        XCTAssertFalse(browser.session.waitingForNetworkMount)
        XCTAssertTrue(browser.session.selection.isEmpty)
        XCTAssertTrue(browser.statusTextForTesting.isEmpty)
    }

    func testNetworkTimeoutRetriesButPolicyLimitsAndCancellationDoNot() throws {
        let key = DirectoryIndexCache.freshnessKey
        let defaults = BrowserStorage.defaults
        let prior = defaults.object(forKey: key)
        defaults.set(60, forKey: key)
        let cache = DirectoryIndexCache.shared
        defer { defaults.set(prior, forKey: key); cache.invalidateDirectory(library) }
        let files = try MediaEnumerator.scan(library)
        cache.store(DirectoryIndexCache.prepareEntry(files, for: library, volume: .network))
        let session = BrowserSession()
        session.load(library)
        XCTAssertEqual(session.volume, .network)
        var batches: [Set<URL>] = []
        session.onNetworkRecovery = { batches.append($0) }
        session.networkReadFailed(files[0].url, error: MediaLimits.Limit.timedOut)
        session.networkReadFailed(files[1].url, error: MediaLimits.Limit.readBudget)
        session.networkReadFailed(files[2].url, error: CancellationError())
        session.refresh()
        XCTAssertTrue(spin { !session.isLoading })
        XCTAssertEqual(batches, [[files[0].url]])
    }

    func testNetworkRecoveryCoalescesFailedFilesAndStopsOnNavigation() throws {
        let key = DirectoryIndexCache.freshnessKey
        let saved = BrowserStorage.defaults.object(forKey: key)
        BrowserStorage.defaults.set(60, forKey: key)
        let cache = DirectoryIndexCache.shared
        defer { BrowserStorage.defaults.set(saved, forKey: key); cache.invalidateDirectory(library) }
        let files = try MediaEnumerator.scan(library)
        cache.store(DirectoryIndexCache.prepareEntry(files, for: library, volume: .network))
        let session = BrowserSession()
        session.load(library)
        XCTAssertEqual(session.volume, .network)
        let a = files[0].url, b = files[1].url
        var batches: [Set<URL>] = []
        session.onNetworkRecovery = { batches.append($0) }
        session.networkReadFailed(a, error: POSIXError(.EIO))
        session.networkReadFailed(a, error: POSIXError(.EIO))
        session.networkReadFailed(b, error: CocoaError(.fileReadCorruptFile))
        session.refresh()
        XCTAssertTrue(spin { !session.isLoading })
        XCTAssertEqual(batches, [[a, b]])
        session.networkReadFailed(a, error: POSIXError(.EIO))
        session.networkReadFailed(b, error: CocoaError(.fileReadCorruptFile))
        session.refresh()
        XCTAssertTrue(spin { !session.isLoading })
        XCTAssertEqual(batches, [[a, b], [a]], "目录可读后旧句柄仍可能 EIO，损坏的图片不能反复读取")
        session.networkReadFailed(a, error: POSIXError(.EIO))
        let other = try makeFolder("另一个目录")
        session.load(other)
        XCTAssertTrue(spin { !session.isLoading })
        XCTAssertEqual(batches.count, 2)
        XCTAssertEqual(session.directory, other)
    }

    func testRecoveringNetworkDetailRetriesOnlyTheActiveVersion() throws {
        let items = try MediaEnumerator.scan(library).filter(\.isPhoto)
        let frame = try PreviewDecoder.decode(url: items[0].url, maxPixelSize: 128)
        let pipeline = PreviewPipeline()
        let lock = NSLock()
        var firstAttempt = true
        pipeline.decodeNetwork = { _, _, _ in
            if lock.withLock({ defer { firstAttempt = false }; return firstAttempt }) { throw POSIXError(.EIO) }
            return frame
        }
        var failures: [URL] = []
        pipeline.onNetworkReadFailure = { url, _ in failures.append(url) }
        pipeline.reset(items: items, displayable: IndexSet(items.indices), volume: .network)
        _ = pipeline.select(index: 0, pixels: 128, direction: 1, prefetchNeighbors: false)
        XCTAssertTrue(spin { failures.count == 1 })
        pipeline.retryNetworkFailures([items[1].url])
        XCTAssertNotNil(pipeline.failure(index: 0, pixels: 128))
        pipeline.retryNetworkFailures(Set(failures))
        XCTAssertTrue(spin { pipeline.cachedPreview(index: 0) === frame })
        XCTAssertNil(pipeline.failure(index: 0, pixels: 128))
    }

    // MARK: - 目录监听

    func testWatcherCanReleaseItsLastReferenceOnTheStreamQueue() throws {
        let folder = try makeFolder("watcher-release")
        let queue = DispatchQueue(label: "RawGlance.tests.watcher-release")
        let released = expectation(description: "监听器在自己的串行队列上释放，后续任务仍可执行")
        queue.async {
            let watcher = DirectoryWatcher(queue: queue)
            watcher.watch(folder)
            // watch 已经在这条队列排好安装。下面这项持有最后一个强引用，
            // 退出时一定在同一条队列上析构，旧的 queue.sync 在这里会自等并崩溃。
            queue.async { [watcher] in
                XCTAssertEqual(watcher.watched, folder.standardizedFileURL)
                queue.async { [weak watcher] in
                    XCTAssertNil(watcher, "FSEvents 上下文不能强持有监听器")
                    released.fulfill()
                }
            }
        }
        wait(for: [released], timeout: 3)
    }

    func testWatcherReportsChangesToDirectChildren() throws {
        let folder = try makeFolder("watched")
        let watcher = DirectoryWatcher()
        defer { watcher.stop() }
        let reported = expectation(description: "这一层多了一个文件")
        watcher.onChange = { reported.fulfill() }
        watcher.watch(folder)
        XCTAssertEqual(watcher.watched?.path, folder.standardizedFileURL.path, "监听的就是这个目录")

        try writeJPEG(folder.appendingPathComponent("new.jpg"), width: 64, height: 64)
        wait(for: [reported], timeout: 8)
    }

    func testEventSentinelAndInvisibleWritesNeverTriggerAnExtraScan() {
        func needs(_ path: String, _ bits: Int) -> Bool {
            DirectoryWatcher.needsRefresh(base: "/test", path: path, flags: FSEventStreamEventFlags(bits))
        }
        XCTAssertFalse(needs("/test", kFSEventStreamEventFlagHistoryDone))
        XCTAssertFalse(needs("/test/.DS_Store", kFSEventStreamEventFlagItemModified))
        XCTAssertFalse(needs("/test/.download", kFSEventStreamEventFlagItemCreated))
        XCTAssertFalse(needs("/test/image.jpg", kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemXattrMod))
        XCTAssertTrue(needs("/test/.download", kFSEventStreamEventFlagItemRenamed))
        XCTAssertTrue(needs("/test/photo.xmp", kFSEventStreamEventFlagItemModified))
        XCTAssertTrue(needs("/test/photo.jpg", kFSEventStreamEventFlagItemInodeMetaMod))
        XCTAssertTrue(needs("/test/child/", kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemCreated))
        XCTAssertTrue(needs("/test", kFSEventStreamEventFlagRootChanged))
        XCTAssertTrue(needs("", kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped))
    }

    func testUnchangedLargeRescanKeepsRevisionButLastFileReplacementIsPublished() throws {
        let dir = try makeFolder("unchanged")
        for n in 0..<2400 {
            try Data([1]).write(to: dir.appendingPathComponent("row\(n).txt", isDirectory: false))
        }
        let session = BrowserSession()
        session.load(dir)
        XCTAssertTrue(spin { !session.isLoading && session.items.count == 2400 })
        let original = session.listingRevision
        session.select(index: 2399)
        let previous = try XCTUnwrap(session.current)
        session.reloadFromDisk()
        XCTAssertTrue(spin { !session.isLoading })
        XCTAssertEqual(session.current, previous)
        XCTAssertEqual(session.listingRevision, original)
        try Data([2, 3]).write(to: previous.url, options: .atomic)
        session.reloadFromDisk()
        XCTAssertTrue(spin { !session.isLoading })
        XCTAssertEqual(session.replacements(since: original), [2399])
        XCTAssertEqual(session.items.last?.size, 2)
        XCTAssertTrue(session.selection.isEmpty, "同名替换文件不能继承删除或移动目标")
    }

    func testSelectionRemappingMatchesFileIdentitiesAcrossScatteredChanges() {
        let original = Array(0..<1000)
        for step in [3, 11, 41, 257] {
            var rows = original
            var change = BrowserSession.FileChange(oldCount: rows.count)
            for first in stride(from: step - 1, to: original.count, by: step) {
                change.removed.insert(integersIn: max(0, first-1)...first)
            }
            for index in change.removed.reversed() { rows.remove(at: index) }
            for index in stride(from: 0, to: rows.count, by: 7) {
                rows.insert(contentsOf: [-1, -2], at: index)
                change.inserted.insert(integersIn: index..<(index + 2))
            }
            for index in rows.indices where index.isMultiple(of: 13) && rows[index] >= 0 {
                rows[index] = -3
                change.replaced.insert(index)
            }
            XCTAssertEqual(change.newCount, rows.count)
            for selection in [IndexSet(original.indices), IndexSet(original.filter { $0 % 13 < 5 }), [0, 53, 999]] {
                let expected = IndexSet(rows.indices.filter { rows[$0] >= 0 && selection.contains(rows[$0]) })
                XCTAssertEqual(change.mapSelection(selection), expected)
            }
        }
    }

    func testLargeRefreshUpdatesMetadataForChangedFilesAndKeepsTheLatestSelection() throws {
        let dir = try makeFolder("large-edits")
        for n in 0..<2200 { try Data([1]).write(to: dir.appendingPathComponent("Photo\(n).jpg")) }
        let s = BrowserSession(cache: ThumbnailCache(root: root.appendingPathComponent("cache"), byteLimit: 0))
        s.load(dir)
        XCTAssertTrue(spin { !s.isLoading && !s.photoCatalog.loadingCache })
        let prior = s.items, kept = prior[10], replaced = prior[1000]
        s.mergeMetadata(PhotoMetadata(camera: "kept"), for: kept)
        s.mergeMetadata(PhotoMetadata(camera: "before"), for: replaced)
        s.selectAll()
        try fm.removeItem(at: prior[1].url)
        try fm.removeItem(at: prior[3].url)
        try Data([1,2,3]).write(to: replaced.url, options: .atomic)
        for name in ["A.jpg", "B.jpg", "Photo7b.jpg"] { try Data([1]).write(to: dir.appendingPathComponent(name)) }
        s.reloadFromDisk()
        s.setSelection([0,1,3,10,1000,2100])
        XCTAssertTrue(spin { !s.isLoading && !s.photoCatalog.loadingCache })
        XCTAssertEqual(s.selectedItems, [prior[0], kept, prior[2100]])
        XCTAssertEqual(s.metadata(for: kept)?.camera, "kept")
        XCTAssertNil(s.photoCatalog.counts.cameras["before"])
        let replacement = try XCTUnwrap(s.items.first { $0.url == replaced.url })
        XCTAssertNil(s.metadata(for: replacement))
        s.mergeMetadata(PhotoMetadata(camera: "after"), for: replacement)
        XCTAssertEqual(s.photoCatalog.counts.cameras["after"], 1)
    }

    /// 子目录深处的变化不算：这一层的清单没变，重读只会让整面墙的文件夹拼贴白算一遍。
    func testWatcherIgnoresChangesDeepInsideSubfolders() throws {
        let folder = try makeFolder("watched-deep")
        let deep = folder.appendingPathComponent("sub", isDirectory: true)
        try fm.createDirectory(at: deep, withIntermediateDirectories: true)
        let watcher = DirectoryWatcher()
        defer { watcher.stop() }
        var reports = 0
        watcher.onChange = { reports += 1 }
        watcher.watch(folder)
        // FSEvents 会把监听开始前一瞬的事件也补报回来（上面刚建的 `sub` 就是一条 Created），
        // 先让这些落定再记账，否则量到的是建目录的余波而不是写入。
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        reports = 0

        try writeJPEG(deep.appendingPathComponent("deep.jpg"), width: 64, height: 64)
        RunLoop.current.run(until: Date().addingTimeInterval(3.0))
        XCTAssertEqual(reports, 0, "子目录里的写入不该让当前这一层重读")

        // 同一个监听器对"这一层"的变化仍然要报：证明上面不是因为它根本没工作。
        let reported = expectation(description: "这一层的变化照常报")
        watcher.onChange = { reported.fulfill() }
        try writeJPEG(folder.appendingPathComponent("here.jpg"), width: 64, height: 64)
        wait(for: [reported], timeout: 8)
    }

    func testStoppedWatcherReportsNothing() throws {
        let folder = try makeFolder("watched-stopped")
        let watcher = DirectoryWatcher()
        var reports = 0
        watcher.onChange = { reports += 1 }
        watcher.watch(folder)
        watcher.stop()
        XCTAssertNil(watcher.watched)
        try writeJPEG(folder.appendingPathComponent("ignored.jpg"), width: 64, height: 64)
        RunLoop.current.run(until: Date().addingTimeInterval(2.0))
        XCTAssertEqual(reports, 0)
    }

    // MARK: - 与浏览会话接线

    @MainActor
    func testClosingOnlyTheWindowPausesReadersAndReopensAtTheSameSelection() throws {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        browser.showWindow(nil)
        defer { window.orderOut(nil) }
        let s = browser.session
        browser.open(library)
        XCTAssertTrue(spin { !s.isLoading })
        s.selectFirst()
        let current = try XCTUnwrap(s.currentURL)
        s.refresh(forceRescan: true)
        browser.stopMediaTasks()
        window.orderOut(nil)
        XCTAssertTrue(s.browsingSuspended)
        XCTAssertTrue(browser.gridController.thumbnails.isPausedForTesting)
        XCTAssertTrue(browser.listController.thumbnails.isPausedForTesting)
        let incoming = try writeJPEG(library.appendingPathComponent("late.jpg"), width: 24, height: 24)
        s.directoryDidChange()
        RunLoop.main.run(until: Date().addingTimeInterval(0.12))
        XCTAssertFalse(s.isLoading)
        XCTAssertNil(s.index(of: incoming))
        browser.showWindow(nil)
        XCTAssertTrue(spin { !s.isLoading && s.index(of: incoming) != nil })
        XCTAssertFalse(browser.gridController.thumbnails.isPausedForTesting)
        XCTAssertEqual(s.currentURL, current)

        browser.openSelection()
        XCTAssertTrue(spin { browser.canvas.displayedURL == current && browser.detailTransitionForTesting == nil })
        browser.canvas.setZoom(2)
        browser.canvas.moveImage(dx: 32, dy: 7)
        let center = browser.canvas.observationCenter
        browser.stopMediaTasks()
        window.orderOut(nil)
        XCTAssertNil(browser.pipeline.cachedPreview(index: browser.index))
        browser.showWindow(nil)
        XCTAssertTrue(spin { !s.isLoading && browser.canvas.displayedURL == current })
        XCTAssertEqual(browser.canvas.zoom, 2)
        XCTAssertEqual(browser.canvas.observationCenter.x, center.x, accuracy: 0.001)
        XCTAssertEqual(browser.canvas.observationCenter.y, center.y, accuracy: 0.001)
        XCTAssertTrue(browser.gridController.thumbnails.isPausedForTesting)
    }

    @MainActor
    func testVersionOnlyRefreshUpdatesOneListRowAndCannotSkipAReorder() throws {
        let browser = BrowserController()
        browser.showWindow(nil)
        defer { browser.window?.orderOut(nil) }
        browser.switchMode(.list)
        browser.open(library)
        let session = browser.session, table = browser.listController.table
        XCTAssertTrue(spin { !session.isLoading })
        browser.window?.layoutIfNeeded()
        let index = try XCTUnwrap(session.items.firstIndex(where: \.isPhoto))
        let file = session.items[index]
        session.select(index: index)
        let other = try XCTUnwrap(table.rowView(atRow: index + 1, makeIfNecessary: true))
        let sizeColumn = table.column(withIdentifier: NSUserInterfaceItemIdentifier("\(SortKey.size.rawValue)"))
        func shownSize() -> String? {
            (table.view(atColumn: sizeColumn, row: index, makeIfNecessary: true) as? NSTableCellView)?.textField?.stringValue
        }
        let priorSize = try XCTUnwrap(shownSize())
        let prior = session.listingRevision
        try writeJPEG(file.url, width: 16, height: 10)
        browser.reloadFolder()
        XCTAssertTrue(spin { !session.isLoading && session.listingRevision != prior })
        XCTAssertEqual(session.replacements(since: prior), IndexSet(integer: index))
        XCTAssertNotEqual(shownSize(), priorSize)
        XCTAssertTrue(table.rowView(atRow: index + 1, makeIfNecessary: false) === other)
        let now = session.listingRevision
        session.setSort(key: .name, ascending: false)
        XCTAssertNil(session.replacements(since: prior))
        XCTAssertNil(session.replacements(since: now))
        XCTAssertNotEqual(session.item(at: index)?.url, file.url)
    }

    func testInPlaceEditBeyondTheSampleIsPickedUpByTheWatcher() throws {
        let browser = BrowserController()
        defer { browser.window?.orderOut(nil) }
        browser.open(library)
        let session = browser.session
        XCTAssertTrue(spin { !session.isLoading })
        let edited = try XCTUnwrap(session.items.filter(\.isPhoto).max { $0.name < $1.name })
        session.select(edited.url)
        let before = try fm.attributesOfItem(atPath: library.path)[.modificationDate] as? Date
        let writer = try FileHandle(forWritingTo: edited.url)
        try writer.seekToEnd()
        try writer.write(contentsOf: Data([1, 2, 3]))
        try writer.close()
        XCTAssertEqual(try fm.attributesOfItem(atPath: library.path)[.modificationDate] as? Date, before)
        XCTAssertTrue(spin(seconds: 5) {
            !session.isLoading && session.current?.size == edited.size + 3
        }, "目录时间不变，改动也不在抽样范围，仍须按文件事件刷新")
        XCTAssertEqual(session.currentURL, edited.url)
    }

    func testEventBurstDuringScanQueuesOneRescanAndNavigationSupersedesIt() throws {
        let session = BrowserSession()
        session.load(library)
        XCTAssertTrue(spin { !session.isLoading })
        var scans = 0
        session.onStatus = { _, kind in if kind == .directory { scans += 1 } }
        session.refresh(forceRescan: true)
        try Data([1]).write(to: library.appendingPathComponent("arrival.dng"))
        for _ in 0..<12 { session.directoryDidChange() }
        XCTAssertTrue(spin { !session.isLoading })
        XCTAssertEqual(scans, 2)
        XCTAssertTrue(session.items.contains { $0.name == "arrival.dng" })
        XCTAssertTrue(DirectoryIndexCache.shared.memorySnapshot(for: library)?.items.contains {
            $0.name == "arrival.dng"
        } == true)
        let next = try makeFolder("Next")
        session.refresh(forceRescan: true)
        session.directoryDidChange()
        session.load(next)
        XCTAssertTrue(spin { !session.isLoading })
        XCTAssertEqual(scans, 4)
        XCTAssertEqual(session.directory, next)
        XCTAssertTrue(session.items.isEmpty)
    }

    @MainActor
    func testDirectoryEventDuringWriteInvalidatesEvenWhenNavigatingAway() throws {
        let operations = FileOperations(trashDirectory: root)
        let browser = BrowserController(fileOperations: operations)
        defer { browser.window?.orderOut(nil) }
        browser.open(library)
        let cache = DirectoryIndexCache.shared
        XCTAssertTrue(spin { !browser.scanning && cache.memorySnapshot(for: self.library) != nil })
        let gate = DispatchSemaphore(value: 0)
        let other = try makeFolder("Another")
        operations.performEdit({
            _ = gate.wait(timeout: .now() + 5)
            return other
        }, completion: { _ in })
        defer { gate.signal() }
        let added = library.appendingPathComponent("outside.raw")
        try Data([1]).write(to: added)
        XCTAssertTrue(spin(seconds: 3) { cache.memorySnapshot(for: self.library) == nil })
        XCTAssertTrue(operations.hasPendingWrites)
        browser.open(other)
        XCTAssertTrue(spin { !browser.scanning })
        browser.open(library)
        XCTAssertTrue(spin { !browser.scanning && browser.session.index(of: added) != nil })
    }

    func testRemovalDuringAnActiveScanAlwaysRequiresANewSnapshot() throws {
        let session = BrowserSession()
        session.load(library)
        XCTAssertTrue(spin { !session.isLoading })
        let first = try XCTUnwrap(session.items.first(where: \.isPhoto))
        var scans = 0
        session.onStatus = { _, kind in if kind == .directory { scans += 1 } }
        session.refresh(forceRescan: true)
        try fm.removeItem(at: first.url)
        session.forget([first.url])
        var stale = false
        session.onChange = { [weak session] in
            if session?.index(of: first.url) != nil { stale = true }
        }
        XCTAssertTrue(spin { !session.isLoading })
        XCTAssertFalse(stale)
        XCTAssertEqual(scans, 2)
        XCTAssertNil(session.index(of: first.url))
    }

    func testUnrelatedPendingWriteDoesNotSwallowCurrentFolderEvents() throws {
        let operations = FileOperations(trashDirectory: root)
        let browser = BrowserController(fileOperations: operations)
        defer { browser.window?.orderOut(nil) }
        browser.open(library)
        XCTAssertTrue(spin { !browser.scanning })
        let gate = DispatchSemaphore(value: 0)
        let other = try makeFolder("Other")
        operations.performEdit({
            _ = gate.wait(timeout: .now() + 5)
            return other
        }, completion: { _ in })
        defer { gate.signal() }
        try Data([9]).write(to: library.appendingPathComponent("new.raw"))
        RunLoop.main.run(until: Date().addingTimeInterval(0.65))
        XCTAssertTrue(operations.hasPendingWrites)
        XCTAssertFalse(browser.session.items.contains { $0.name == "new.raw" })
        gate.signal()
        XCTAssertTrue(spin { browser.session.items.contains { $0.name == "new.raw" } })
    }

    func testOpeningAFolderWatchesExactlyThatFolder() throws {
        let folder = try makeFolder("session-watch")
        try writeJPEG(folder.appendingPathComponent("a.jpg"), width: 64, height: 64)
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        defer { window.orderOut(nil) }
        browser.switchMode(.grid)
        browser.open(folder)
        XCTAssertTrue(spin(seconds: 15) { !browser.scanning && browser.session.items.count == 1 })
        XCTAssertEqual(browser.watchedDirectoryForTesting?.path, folder.standardizedFileURL.path)
    }

    /// 保鲜期是"零 I/O 直接给缓存"的捷径；FSEvents 报过变化时必须绕开它。
    ///
    /// 两段：先钉缓存那一层的语义（TTL 内给旧清单，`validate: false` 因目录 mtime 变了而不命中），
    /// 再钉用户看得见的结果——不用手动刷新，新文件自己出现在墙上。
    func testAFileAddedWhileBrowsingShowsUpWithoutManualRefresh() throws {
        let folder = try makeFolder("freshness")
        try writeJPEG(folder.appendingPathComponent("first.jpg"), width: 64, height: 64)
        let previous = BrowserStorage.defaults.object(forKey: DirectoryIndexCache.freshnessKey)
        BrowserStorage.defaults.set(600, forKey: DirectoryIndexCache.freshnessKey)
        addTeardownBlock {
            if let previous { BrowserStorage.defaults.set(previous, forKey: DirectoryIndexCache.freshnessKey) }
            else { BrowserStorage.defaults.removeObject(forKey: DirectoryIndexCache.freshnessKey) }
        }

        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        defer { window.orderOut(nil) }
        browser.switchMode(.grid)
        browser.open(folder)
        XCTAssertTrue(spin(seconds: 15) { !browser.scanning && browser.session.items.count == 1 },
                      "先让这个目录进一次清单缓存")

        try writeJPEG(folder.appendingPathComponent("second.jpg"), width: 64, height: 64)
        XCTAssertEqual(DirectoryIndexCache.shared.listing(for: folder)?.count, 1,
                       "保鲜期内照旧直接给缓存清单：这是保鲜期本来的语义")
        XCTAssertNil(DirectoryIndexCache.shared.listing(for: folder, validate: false),
                     "知道目录变了时不能走缓存：目录 mtime 一动就该重扫")

        XCTAssertTrue(spin(seconds: 15) { browser.session.items.count == 2 },
                      "监听报过变化后应当自己看到新文件（实际 \(browser.session.items.count) 项）")
    }

    // MARK: - 侧栏与工具栏

    func testMountNotificationRebuildsTheSidebarVolumeList() throws {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        defer { window.orderOut(nil) }
        let before = browser.sidebarReloadCountForTesting
        // 真挂一块盘不适合放进自动化用例；这里只钉接线：系统那条通知必须让侧栏重建。
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didMountNotification, object: nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        XCTAssertGreaterThan(browser.sidebarReloadCountForTesting, before, "插盘后侧栏要重建卷列表")
    }

    /// 正在浏览的盘被拔掉：要如实说"目录不可用"，而不是继续摆着上一次的清单（保鲜期那条零 I/O
    /// 捷径正好会摆旧清单），也不能继续盯着一个不存在的目录。
    ///
    /// 真实共享的拔插由探针 `dropout` 模式验收（`umount` 正在浏览的挂载点），这里钉的是处理逻辑。
    func testUnmountNotificationMarksAVanishedDirectoryUnusable() throws {
        let folder = try makeFolder("vanishing")
        try writeJPEG(folder.appendingPathComponent("a.jpg"), width: 64, height: 64)
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        defer { window.orderOut(nil) }
        browser.switchMode(.grid)
        browser.open(folder)
        XCTAssertTrue(spin(seconds: 15) { !browser.scanning && browser.session.items.count == 1 })

        try FileManager.default.removeItem(at: folder)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didUnmountNotification, object: nil,
                                                   userInfo: [NSWorkspace.volumeURLUserInfoKey: root as Any])
        XCTAssertTrue(spin(seconds: 15) { browser.session.loadError != nil },
                      "目录随着盘没了，必须报错而不是继续显示旧清单")
        XCTAssertTrue(browser.session.items.isEmpty)
        XCTAssertNil(browser.watchedDirectoryForTesting, "盘没了就不该继续盯着这个目录")
    }

    func testZoomControlSaysTheSameDirectionItDoes() throws {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        defer { window.orderOut(nil) }
        browser.switchMode(.grid)
        window.layoutIfNeeded()
        let tips = browser.zoomSegmentToolTipsForTesting
        XCTAssertEqual(tips.count, 2, "−/+ 两个分段都要有提示：\(tips)")
        // − 让照片变小、一行更多张（`GridZoom` 顺序是 9/7/5/3），文字不能反过来说。
        XCTAssertFalse(tips[0].contains("少"), "− 的提示不能写成一行更少张：\(tips[0])")
        XCTAssertFalse(tips[1].contains("多"), "+ 的提示不能写成一行更多张：\(tips[1])")
        let before = browser.gridController.zoom.columns
        browser.stepZoomForTesting(-1)
        XCTAssertGreaterThan(browser.gridController.zoom.columns, before, "− 的走向必须是一行更多张")
    }

    func testStreamlinedToolbarAndBottomPathBarAtLaunch() throws {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        defer { window.orderOut(nil) }
        window.layoutIfNeeded()
        let identifiers = Set(window.toolbar?.items.map(\.itemIdentifier) ?? [])
        XCTAssertTrue(identifiers.contains(.navigationBack) && identifiers.contains(.navigationForward),
                      "顶部工具栏应保留返回与前进按钮")
        XCTAssertFalse(identifiers.contains(.navigationUp), "顶部工具栏不再放上一级按钮")
        XCTAssertFalse(identifiers.contains(.folderPath), "路径栏已下移至底栏")
        XCTAssertFalse(identifiers.contains(.zoomLabel), "顶部工具栏已去掉每行张数文字标签")
        XCTAssertTrue(browser.addressBarForTesting.window === window, "启动时底部路径栏已挂载到窗口底栏")
    }
}

extension LiveRefreshTests {
    @MainActor
    func testSharedThumbnailArrivalRepairsTheLiveListRowWithoutReloadingIt() throws {
        let dir = try makeFolder("late-shared")
        let photo = dir.appendingPathComponent("image.jpg")
        // Keep the row on its placeholder until another view supplies the shared preview.
        try Data([1, 2, 3]).write(to: photo)
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        browser.showWindow(nil)
        defer { window.orderOut(nil) }
        browser.switchMode(.list)
        let list = browser.listController
        browser.open(dir)
        XCTAssertTrue(spin { !browser.scanning && browser.session.items.count == 1 })
        window.layoutIfNeeded()
        let item = try XCTUnwrap(browser.session.items.first)
        let row = try XCTUnwrap(list.table.rowView(atRow: 0, makeIfNecessary: true))
        let host = try XCTUnwrap(window.contentView)
        let image = try PreviewDecoder.decode(url: library.appendingPathComponent("Photo1.jpg"), maxPixelSize: 128)
        XCTAssertNil(list.transitionSource(at: 0, in: host, fallback: nil))
        ThumbnailMemoryStore.shared.store(image, url: item.url, version: item.version, edge: 512)
        XCTAssertTrue(list.thumbnail(at: 0) === image.image)
        list.requestVisibleThumbnails()
        XCTAssertTrue(row === list.table.rowView(atRow: 0, makeIfNecessary: false))
        XCTAssertTrue(list.transitionSource(at: 0, in: host, fallback: nil)?.image === image.image)
    }
}
