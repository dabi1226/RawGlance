import AppKit
import XCTest
@testable import PhotoBrowser
@testable import PhotoBrowserCore

/// Exercise scheduler transitions without exhausting the host's RAM.
final class MemoryPressureTests: WallTestCase {
    private func preview() throws -> DecodedPreview {
        try PreviewDecoder.decode(url: library.appendingPathComponent("Photo1.jpg"), maxPixelSize: 80)
    }

    func testRecoveryRequiresSustainedRelief() {
        var changes: [MemoryPressureLevel] = []
        let monitor = MemoryPressureMonitor(recoveryDelay: 0.04) { changes.append($0) }
        monitor.receive(.warning)
        monitor.receive(.normal)
        monitor.receive(.critical)
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertEqual(changes, [.warning, .critical])
        monitor.receive(.normal)
        XCTAssertEqual(monitor.level, .critical)
        XCTAssertTrue(spin { monitor.level == .normal })
        XCTAssertEqual(changes, [.warning, .critical, .normal])
    }

    @MainActor
    func testManualBudgetNeverChangesAndDynamicModeRecoversAcrossAllPools() {
        let key = ThumbnailMemoryStore.memoryBudgetKey
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: key)
        let browser = BrowserController()
        defer {
            if let saved { defaults.set(saved, forKey: key) }
            else { defaults.removeObject(forKey: key) }
            browser.updateMemoryPressure(.normal)
            browser.applyMemoryBudget()
            browser.window?.orderOut(nil)
        }
        func verify(_ choice: Double) {
            let b = ThumbnailMemoryBudget(totalGiB: choice)
            XCTAssertEqual(ThumbnailMemoryStore.shared.budget, b.sharedBytes)
            XCTAssertEqual(browser.gridController.thumbnails.memoryBudget, b.gridBytes)
            XCTAssertEqual(browser.listController.thumbnails.memoryBudget, b.listBytes)
            XCTAssertEqual(b.sharedBytes + b.gridBytes + b.listBytes, b.totalBytes)
        }
        for savedChoice: Double in [4, 2, 1, 0.5] {
            defaults.set(savedChoice, forKey: key)
            browser.applyMemoryBudget()
            for level in [MemoryPressureLevel.normal, .warning, .critical, .normal] {
                browser.updateMemoryPressure(level)
                XCTAssertEqual(defaults.double(forKey: key), savedChoice)
                verify(savedChoice)
            }
        }
        defaults.removeObject(forKey: key)
        browser.applyMemoryBudget()
        browser.updateMemoryPressure(.critical)
        verify(0.5)
        browser.updateMemoryPressure(.normal)
        verify(ThumbnailMemoryBudget.dynamic().totalGiB)
        XCTAssertNil(defaults.object(forKey: key))
    }

    @MainActor
    func testWallTrimsItsMarginWithoutDecodingDisplayedCellsAgain() throws {
        let directory = root.appendingPathComponent("grid", isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let template = try writeJPEG(directory.appendingPathComponent("00.jpg"), width: 72, height: 54)
        for i in 1..<90 {
            try fm.copyItem(at: template, to: directory.appendingPathComponent("\(i).jpg"))
        }
        let browser = BrowserController()
        browser.showWindow(nil)
        defer { browser.window?.orderOut(nil) }
        browser.open(directory)
        let grid = browser.gridController
        let pipeline = grid.thumbnails
        XCTAssertTrue(spin {
            let visible = grid.visibleIndexesForTesting
            return !browser.scanning && !visible.isEmpty && visible.allSatisfy { pipeline.preview(at: $0) != nil }
        })
        let visible = grid.visibleIndexesForTesting
        XCTAssertGreaterThan(pipeline.wantedCount, visible.count)
        let delivered = pipeline.producedCount
        grid.setMemoryPressure(.critical)
        XCTAssertEqual(pipeline.wantedIndicesForTesting, visible)
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertEqual(pipeline.producedCount, delivered, "清理缓存不应重新读取已显示的格子")
        grid.setMemoryPressure(.normal)
        XCTAssertTrue(spin { pipeline.wantedCount > visible.count })
    }

    func testPressureStopsActiveReadAndMarginsButKeepsVisibleRequests() throws {
        let image = try preview().image
        let files = try MediaEnumerator.scan(library).filter(\.isPhoto)
        let pipeline = ThumbnailPipeline(maxPixelSize: 80)
        let lock = NSLock()
        let release = DispatchSemaphore(value: 0)
        var started = false
        var interrupted = false
        pipeline.maxConcurrentJobs = 1
        pipeline.cancellableBoundedDecode = { url, _, _, keep in
            if url == files[1].url {
                lock.withLock { started = true }
                _ = release.wait(timeout: .now() + 3)
                if !keep() {
                    lock.withLock { interrupted = true }
                    throw CancellationError()
                }
            }
            return ThumbnailResult(image: image, source: .full, bytesRead: 1, sourceDimensions: (1200, 800))
        }
        defer { release.signal(); pipeline.setPaused(true) }
        pipeline.reset(items: files, prefetching: IndexSet(files.indices))
        pipeline.request(indices: [0], prefetchFrom: 1)
        XCTAssertTrue(spin { lock.withLock { started } })
        pipeline.setMemoryPressure(.warning)
        pipeline.request(indices: [2, 3], visibleCount: 1, prefetchFrom: 4)
        release.signal()
        XCTAssertTrue(spin { lock.withLock { interrupted } && pipeline.preview(at: 2) != nil })
        XCTAssertEqual(pipeline.wantedIndicesForTesting, [2])
        XCTAssertNil(pipeline.preview(at: 1))
        XCTAssertNil(pipeline.preview(at: 3))
        XCTAssertNil(pipeline.preview(at: 4))
        pipeline.setMemoryPressure(.normal)
        XCTAssertTrue(spin { pipeline.preview(at: 3) != nil && pipeline.preview(at: 4) != nil })
    }

    func testTinyCacheDoesNotSpinRedecodingTheSameDemand() throws {
        let image = try preview()
        let pipeline = ThumbnailPipeline(maxPixelSize: 80, memoryBudget: 1, decode: { _, _ in image }, boundedDecode: nil)
        let files = (0..<12).map { root.appendingPathComponent("\($0).jpg") }
        pipeline.reset(files: files)
        var deliveries = [Int: Int]()
        pipeline.onReady = { deliveries[$0, default: 0] += 1 }
        defer { pipeline.setPaused(true) }
        pipeline.request(indices: Array(files.indices))
        XCTAssertTrue(spin { deliveries.count == files.count })
        RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        XCTAssertTrue(deliveries.values.allSatisfy { $0 == 1 })
    }

    func testCurrentOriginalSurvivesPressureAndOnlyCurrentSelectionWarmsAfterwards() throws {
        let image = try preview()
        let pipeline = PreviewPipeline { _, _ in image }
        let files = (0..<12).map { root.appendingPathComponent("\($0).jpg") }
        pipeline.reset(files: files)
        defer { pipeline.suspend() }
        pipeline.setMemoryPressure(.critical)
        _ = pipeline.select(index: 3, pixels: 80, direction: 1)
        XCTAssertTrue(spin { pipeline.cachedPreview(index: 3) != nil })
        XCTAssertNil(pipeline.cachedPreview(index: 4))
        _ = pipeline.select(index: 9, pixels: 80, direction: 1)
        XCTAssertTrue(spin { pipeline.cachedPreview(index: 9) != nil })
        pipeline.setMemoryPressure(.normal)
        XCTAssertTrue(spin { pipeline.cachedPreview(index: 10) != nil })
        XCTAssertNil(pipeline.cachedPreview(index: 4))
        pipeline.setMemoryPressure(.warning)
        XCTAssertNotNil(pipeline.cachedPreview(index: 9))
        XCTAssertNil(pipeline.cachedPreview(index: 10))
    }

    func testCriticalPressureDeclinesOptionalWritesWithoutClearingDiskCache() throws {
        let cache = ThumbnailCache(root: root.appendingPathComponent("cache"), byteLimit: 10_000_000)
        let image = try preview().image
        let file = library.appendingPathComponent("Photo1.jpg")
        let stamp = ThumbnailCache.stamp(of: file)
        func write(_ size: Int) {
            cache.store(.init(url: file, pixelSize: size, image: image,
                              fileSize: stamp.size, modified: stamp.modified))
            _ = cache.flush()
        }
        write(80)
        XCTAssertEqual(cache.entryCount, 1)
        cache.setMemoryPressure(.critical)
        write(160)
        XCTAssertEqual(cache.entryCount, 1)
        XCTAssertNotNil(cache.image(for: .init(url: file, pixelSize: 80)))
        cache.setMemoryPressure(.normal)
        write(160)
        XCTAssertEqual(cache.entryCount, 2)
    }

    func testFolderAndListMarginsWaitForRecovery() throws {
        let cache = ThumbnailCache(root: root.appendingPathComponent("cache"), byteLimit: 0)
        let lock = NSLock()
        var scanned: [URL] = []
        let folder = FolderPreviewProvider(diskCache: cache, scan: { url in
            lock.withLock { scanned.append(url) }
            return []
        })
        folder.setMemoryPressure(.warning)
        folder.setPrefetchFolders([.init(folder: library, modified: nil)], quadrant: 256, isNetwork: true)
        XCTAssertEqual(folder.activeBackgroundCountForTesting, 0)
        XCTAssertTrue(lock.withLock { scanned.isEmpty })
        folder.setMemoryPressure(.normal)
        // The provider's scans metric only counts visible folder work. Observe
        // the scanner itself to prove the queued offscreen folder resumed.
        XCTAssertTrue(spin { lock.withLock { scanned == [self.library] } })
        XCTAssertEqual(folder.scans, 0)

        let files = try MediaEnumerator.scan(library).filter(\.isPhoto)
        let list = ThumbnailPipeline(maxPixelSize: ThumbnailTier.small.pixels,
                                     memoryBudget: ThumbnailMemoryStore.preferredMemoryBudget.listBytes)
        list.setMemoryPressure(.critical)
        list.reset(items: files)
        list.request(indices: [3, 2, 4], visibleCount: 1)
        defer { list.setPaused(true) }
        XCTAssertEqual(list.wantedIndicesForTesting, [3])
        XCTAssertTrue(spin { list.preview(at: 3) != nil })
        list.setMemoryPressure(.normal)
        XCTAssertEqual(list.wantedIndicesForTesting, [3, 2, 4])
        XCTAssertTrue(spin { list.preview(at: 2) != nil && list.preview(at: 4) != nil })
    }
}
