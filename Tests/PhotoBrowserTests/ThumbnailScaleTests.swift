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
