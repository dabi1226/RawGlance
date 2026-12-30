import AppKit
import XCTest
@testable import PhotoBrowser
@testable import PhotoBrowserCore

final class ThumbnailScaleTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)

    private func item(_ name: String) -> MediaItem {
        let url = root.appendingPathComponent(name, isDirectory: false)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        return MediaItem(url: url, name: name, kind: MediaKind(extension: url.pathExtension), isDirectory: false,
                         size: 12345, modified: date, created: date, fileID: 0)
    }

    private func picture(_ edge: Int) throws -> CGImage {
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: edge, height: edge * 3 / 4, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        return try XCTUnwrap(bitmap.makeImage())
    }

    private func waitUntil(_ ready: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(2)
        while Date() < end {
            if ready() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        return ready()
    }

    func testTransientFolderErrorDoesNotPersistAsAnEmptyFolder() {
        let folder = root.appendingPathComponent("retry", isDirectory: true)
        var reads = 0
        let provider = FolderPreviewProvider(diskCache: ThumbnailCache(root: root, byteLimit: 0), scan: { _ in
            reads += 1
            if reads == 1 { throw POSIXError(.EIO) }
            return []
        })
        var delivered = 0
        for i in 1...3 {
            provider.request(folder: folder, quadrant: 256, isNetwork: true) { _ in delivered += 1 }
            XCTAssertTrue(waitUntil { delivered == i })
        }
        XCTAssertEqual(reads, 2, "A successful empty listing may be cached, an I/O failure may not")
    }

    func testOnlyFailedNetworkFoldersRequestRecovery() {
        let failed = root.appendingPathComponent("Interrupted", isDirectory: true)
        let empty = root.appendingPathComponent("Empty", isDirectory: true)
        let provider = FolderPreviewProvider(diskCache: ThumbnailCache(root: root, byteLimit: 0),
                                             scan: { folder in
            if folder == failed { throw POSIXError(.EIO) }
            return []
        })
        var failures: [URL] = []
        provider.onNetworkReadFailure = { url, error in
            XCTAssertEqual((error as NSError).code, Int(EIO))
            failures.append(url)
        }
        for folder in [failed, empty] {
            provider.request(folder: folder, quadrant: 256, isNetwork: true) { _ in }
        }
        XCTAssertTrue(waitUntil { provider.pendingCountForTesting == 0 })
        XCTAssertEqual(failures, [failed])
    }

    func testPreparedNetworkFoldersCannotBypassTheVisibleSetOrStartUnboundedUpgrades() {
        let paths = (0..<100).map { root.appendingPathComponent("folder\($0)", isDirectory: true) }
        let lock = NSLock()
        var scans = [URL]()
        let provider = FolderPreviewProvider(diskCache: ThumbnailCache(root: root, byteLimit: 0),
            scan: { url in lock.withLock { scans.append(url) }; return [] })
        provider.setVisibleFolders(Set(paths.prefix(12)))
        for folder in paths {
            provider.request(folder: folder, quadrant: 256, isNetwork: true) { _ in }
        }
        XCTAssertTrue(waitUntil { provider.pendingCountForTesting == 0 })
        XCTAssertEqual(lock.withLock { Set(scans) }, Set(paths.prefix(12)))
        provider.setPrefetchFolders(paths.dropFirst(12).map { .init(folder: $0, modified: nil) },
                                    quadrant: 256, isNetwork: true)
        XCTAssertTrue(waitUntil { provider.activeBackgroundCountForTesting == 0 })
        XCTAssertEqual(lock.withLock { Set(scans) }, Set(paths.prefix(14)))
        let jpeg = item("picture.jpg")
        let camera = MediaItem(url: jpeg.url, name: jpeg.name, kind: .image, isDirectory: false,
                               size: 15 * 1024 * 1024, modified: jpeg.modified, created: jpeg.created, fileID: 0)
        XCTAssertFalse(FolderPreviewProvider.canUpgrade([jpeg], quadrant: 256))
        XCTAssertTrue(FolderPreviewProvider.canUpgrade([jpeg], quadrant: 576))
        XCTAssertFalse(FolderPreviewProvider.canUpgrade([jpeg, camera], quadrant: 576))
        XCTAssertFalse(FolderPreviewProvider.canUpgrade([item("sensor.rw2")], quadrant: 576))
    }

    func testAbandonedNetworkFolderCannotOccupyLastLocalSlot() {
        let remote = root.appendingPathComponent("Remote", isDirectory: true)
        let local = root.appendingPathComponent("Local", isDirectory: true)
        let entered = expectation(description: "SMB 读取正在等待")
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let provider = FolderPreviewProvider(diskCache: ThumbnailCache(root: root, byteLimit: 0),
                                             scan: { folder in
            if folder == remote { entered.fulfill(); _ = gate.wait(timeout: .now() + 4) }
            return []
        })
        provider.setMemoryPressure(.critical)
        provider.request(folder: remote, quadrant: 256, isNetwork: true) { _ in XCTFail("旧请求已取消") }
        wait(for: [entered], timeout: 2)
        provider.reset()
        var done = false
        provider.request(folder: local, quadrant: 256) { _ in done = true }
        XCTAssertTrue(waitUntil { done })
    }

    func testHiddenWallCannotRunFolderPrefetch() {
        let started = expectation(description: "回到照片墙后继续预热")
        let provider = FolderPreviewProvider(diskCache: ThumbnailCache(root: root, byteLimit: 0), scan: { _ in
            started.fulfill()
            return []
        })
        provider.setPaused(true)
        provider.setPrefetchFolders([.init(folder: root, modified: nil)], quadrant: 256, isNetwork: true)
        provider.setVisibleFolders([])
        XCTAssertEqual(provider.activeBackgroundCountForTesting, 0)
        provider.setPaused(false)
        wait(for: [started], timeout: 2)
    }

    func testUnreadablePrefetchYieldsToNextFolderWithoutRetry() {
        let first = root.appendingPathComponent("denied", isDirectory: true)
        let second = root.appendingPathComponent("available", isDirectory: true)
        var order: [URL] = []
        let provider = FolderPreviewProvider(diskCache: ThumbnailCache(root: root, byteLimit: 0), scan: { folder in
            order.append(folder)
            // 只在第一次失败。回归时能检出多出来的一次重试，也不会留下永久循环。
            if folder == first && order.count == 1 { throw CocoaError(.fileReadNoPermission) }
            return []
        })
        provider.setPrefetchFolders([first, second].map { .init(folder: $0, modified: nil) },
                                    quadrant: 256, isNetwork: true)
        XCTAssertTrue(waitUntil { provider.activeBackgroundCountForTesting == 0 })
        XCTAssertEqual(order, [first, second])
    }

    func testFolderPrefetchRespectsCurrentGenerationAtAdmissionAndPublication() {
        var scans = 0
        let provider = FolderPreviewProvider(diskCache: ThumbnailCache(root: root, byteLimit: 0), scan: { _ in
            scans += 1
            return []
        })
        let target = FolderPreviewProvider.PrefetchTarget(folder: root, modified: nil)
        func warm() {
            provider.setPrefetchFolders([target], quadrant: 256, isNetwork: true)
            XCTAssertTrue(waitUntil { provider.activeBackgroundCountForTesting == 0 })
        }
        warm()
        XCTAssertEqual(scans, 1)
        provider.reset()
        warm()
        XCTAssertEqual(scans, 2, "返回目录后，前一代的记录不能阻止新一代预热")
        warm()
        XCTAssertEqual(scans, 2, "新一代的结果必须能写入缓存并阻止重复预热")
    }

    func testReturningFolderCannotBeCompletedByAbandonedRequest() throws {
        let firstEntered = expectation(description: "旧格子已开始读取")
        let release = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var scans = 0
        let photo = item("preview.jpg")
        let image = try picture(128)
        let provider = FolderPreviewProvider(diskCache: ThumbnailCache(root: root, byteLimit: 0), scan: { _ in
            lock.lock()
            scans += 1
            let first = scans == 1
            lock.unlock()
            if first {
                firstEntered.fulfill()
                _ = release.wait(timeout: .now() + 2)
                return []
            }
            return [photo]
        }, decode: { _, _ in DecodedPreview(image: image) })
        provider.request(folder: root, quadrant: 256, subscriber: "cell") { _ in
            XCTFail("旧格子不应收到结果")
        }
        wait(for: [firstEntered], timeout: 2)
        provider.setVisibleFolders([])
        provider.setVisibleFolders([root])
        let returned = expectation(description: "滚回原位的格子拿到新结果")
        provider.request(folder: root, quadrant: 256, subscriber: "cell") { preview in
            XCTAssertEqual(preview?.imageCount, 1)
            returned.fulfill()
        }
        release.signal()
        wait(for: [returned], timeout: 2)
        XCTAssertTrue(waitUntil { provider.scans == 2 })
        XCTAssertEqual(provider.cachedPreview(folder: root, quadrant: 256)?.imageCount, 1)
    }

    func testObsoleteVideoDoesNotStartAVFoundation() {
        let video = item("obsolete.mov")
        XCTAssertThrowsError(try VideoPosterStore().poster(for: video.url, maxPixelSize: 512,
            stamp: video.version, shouldContinue: { false })) {
            XCTAssertTrue($0 is CancellationError)
        }
    }

    func testVideoDurationQueueSkipsRecycledCellsAndKeepsSharedSubscribers() {
        let gate = DispatchSemaphore(value: 0)
        let locked = NSLock()
        let started = expectation(description: "读取第一个视频")
        let delivered = expectation(description: "滚动落点收到时长")
        var names = [String]()
        let store = VideoPosterStore(memoryBudget: 1024) { url, keep in
            locked.withLock { names.append(url.lastPathComponent) }
            if url.lastPathComponent == "start.mov" {
                started.fulfill()
                _ = gate.wait(timeout: .now() + 3)
                guard keep() else { throw CancellationError() }
            }
            return VideoPosterInfo(duration: 3, pixelSize: .zero)
        }
        let stamp = MediaVersion(size: 128, modified: 10)
        var tokens = [VideoPosterStore.InfoToken]()
        func transient(_ name: String) {
            let token = VideoPosterStore.InfoToken()
            tokens.append(token)
            store.info(for: root.appendingPathComponent(name), stamp: stamp, token: token) { _ in
                XCTFail("被回收的格子不应收到旧文件时长")
            }
        }
        transient("start.mov")
        wait(for: [started], timeout: 2)
        for n in 1...40 { transient("old\(n).mov") }
        transient("visible.mov")
        let current = root.appendingPathComponent("visible.mov")
        store.info(for: current, stamp: stamp) {
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertEqual($0?.durationText, "0:03")
            delivered.fulfill()
        }
        tokens.removeAll()
        gate.signal()
        wait(for: [delivered], timeout: 2)
        XCTAssertEqual(locked.withLock { names }, ["start.mov", "visible.mov"])
        XCTAssertEqual(store.cachedInfo(for: current, stamp: stamp)?.duration, 3)
    }

    func testClearingWhileReadingVideoDoesNotLendTheOldDurationToTheNewCell() {
        let started = expectation(description: "首次读取已经开始")
        let fresh = expectation(description: "清理后的新格子独立请求时长")
        let finish = DispatchSemaphore(value: 0)
        var calls = 0
        let store = VideoPosterStore(memoryBudget: 1024) { _, _ in
            calls += 1
            if calls == 1 {
                started.fulfill()
                _ = finish.wait(timeout: .now() + 3)
            }
            return VideoPosterInfo(duration: calls == 1 ? 11 : 23, pixelSize: CGSize(width: 320, height: 180))
        }
        let url = root.appendingPathComponent("replaced.mov")
        let stamp = MediaVersion(size: 128, modified: 10)
        var old: VideoPosterStore.InfoToken? = .init()
        store.info(for: url, stamp: stamp, token: old) { _ in XCTFail("原格子已经离开") }
        withExtendedLifetime(old) { wait(for: [started], timeout: 2) }
        old = nil
        store.removeAll()
        store.info(for: url, stamp: stamp) { info in
            XCTAssertEqual(info?.duration, 23)
            fresh.fulfill()
        }
        finish.signal()
        wait(for: [fresh], timeout: 2)
        XCTAssertEqual(store.cachedInfo(for: url, stamp: stamp)?.duration, 23)
    }

    func testReturningVideoGetsAFreshRequestDuringCancellation() {
        let started = expectation(description: "首次读取")
        let cancelled = expectation(description: "旧请求已失效")
        let received = expectation(description: "重新进入视口")
        let check = DispatchSemaphore(value: 0)
        let finish = DispatchSemaphore(value: 0)
        var first = true
        let store = VideoPosterStore(memoryBudget: 1024) { _, keep in
            if first {
                first = false
                started.fulfill()
                _ = check.wait(timeout: .now() + 3)
                XCTAssertFalse(keep())
                cancelled.fulfill()
                _ = finish.wait(timeout: .now() + 3)
                throw CancellationError()
            }
            return VideoPosterInfo(duration: 17, pixelSize: .zero)
        }
        let url = root.appendingPathComponent("same.mov")
        var old: VideoPosterStore.InfoToken? = .init()
        store.info(for: url, stamp: .init(size: 16, modified: 1), token: old) { _ in XCTFail("旧格子已经离开") }
        withExtendedLifetime(old) { wait(for: [started], timeout: 2) }
        old = nil
        check.signal()
        wait(for: [cancelled], timeout: 2)
        store.info(for: url, stamp: .init(size: 16, modified: 1)) { info in
            XCTAssertEqual(info?.durationText, "0:17")
            received.fulfill()
        }
        finish.signal()
        wait(for: [received], timeout: 2)
    }

    @MainActor
    func testGridVideoDecodeForwardsCancellationBeforeAccessingTheFile() throws {
        let wall = MediaGridViewController(session: BrowserSession())
        let decode = try XCTUnwrap(wall.thumbnails.cancellableBoundedDecode)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
        XCTAssertThrowsError(try decode(url, 1536, nil, { false })) {
            XCTAssertTrue($0 is CancellationError)
        }
    }
}
