import XCTest
import AppKit
import ImageIO
import AVFoundation
import UniformTypeIdentifiers
@testable import PhotoBrowser
@testable import PhotoBrowserCore

final class RefinementTests: WallTestCase {
    private func fingerprint(_ image: CGImage) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 8 * 8 * 4)
        bytes.withUnsafeMutableBytes { raw in
            let context = CGContext(data: raw.baseAddress, width: 8, height: 8,
                bitsPerComponent: 8, bytesPerRow: 32, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.draw(image, in: CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        return bytes
    }

    func testAllEightOrientationsAgreeAcrossQuickThumbnailAndOriginal() throws {
        let context = CGContext(data: nil, width: 900, height: 600, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        for (i, color) in [NSColor.red, .green, .blue, .yellow].enumerated() {
            context.setFillColor(color.cgColor)
            context.fill(CGRect(x: (i % 2) * 450, y: (i / 2) * 300, width: 450, height: 300))
        }
        let image = context.makeImage()!
        for orientation in 1...8 {
            let url = root.appendingPathComponent("orientation-\(orientation).jpg")
            let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(destination, image, [
                kCGImagePropertyOrientation: orientation,
                kCGImageDestinationEmbedThumbnail: true,
                kCGImageDestinationLossyCompressionQuality: 1.0
            ] as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            // Force the bounded path while keeping a complete, valid JPEG before the padding.
            let handle = try FileHandle(forWritingTo: url)
            try handle.seekToEnd(); try handle.write(contentsOf: Data(repeating: 0, count: 300_000)); try handle.close()
            let decoded = try PreviewDecoder.decode(url: url, maxPixelSize: 256)
            let original = decoded.image
            let network = try PreviewDecoder.decodeNetwork(url: url, maxPixelSize: 256, shouldContinue: { true })
            XCTAssertEqual(network.sourcePixelSize, decoded.sourcePixelSize)
            XCTAssertEqual(fingerprint(network.image), fingerprint(original))
            XCTAssertEqual(decoded.sourcePixelSize, orientation <= 4
                ? CGSize(width: 900, height: 600) : CGSize(width: 600, height: 900))
            let thumbnail = try ThumbnailDecoder.decode(url: url, maxPixelSize: 256).image
            XCTAssertEqual(original.width > original.height, orientation <= 4)
            let embedded = try XCTUnwrap(ThumbnailDecoder.decodeQuickly(url: url, maxPixelSize: 256)?.image)
            for candidate in [thumbnail, embedded] {
                let difference = zip(fingerprint(original), fingerprint(candidate)).map { abs(Int($0) - Int($1)) }.reduce(0, +) / 256
                XCTAssertLessThan(difference, 12, "Orientation \(orientation): rotated/mirrored pixels must agree")
            }
        }
    }

    func testNewViewportStartsWhileOldReadsAreBlockedAndPauseStopsDispatch() throws {
        let gate = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var started = Set<String>()
        let image = try PreviewDecoder.decode(url: library.appendingPathComponent("Photo1.jpg"), maxPixelSize: 32)
        let pipeline = ThumbnailPipeline(boundedDecode: { url, _ in
            lock.lock(); started.insert(url.lastPathComponent); lock.unlock()
            if url.lastPathComponent != "new.jpg" { gate.wait() }
            return ThumbnailResult(image: image.image, source: .full, bytesRead: 0)
        })
        defer { gate.signal(); gate.signal() }
        pipeline.reset(files: ["old-a.jpg", "old-b.jpg", "new.jpg"].map { root.appendingPathComponent($0) })
        pipeline.request(indices: [0, 1])
        XCTAssertTrue(spin { lock.lock(); defer { lock.unlock() }; return started.count == 2 })
        pipeline.request(indices: [2])
        XCTAssertTrue(spin(seconds: 2) { pipeline.preview(at: 2) != nil }, "A new viewport has a reserved worker")
        XCTAssertNil(pipeline.preview(at: 0))
        pipeline.setPaused(true)
        gate.signal(); gate.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertNil(pipeline.preview(at: 0), "Obsolete results cannot publish")
    }

    func testBackgroundPrefetchYieldsToTheViewportAndKeepsWarming() throws {
        let folder = root.appendingPathComponent("prefetch", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for index in 0..<5 {
            try writeJPEG(folder.appendingPathComponent("\(index).jpg"), width: 32, height: 32)
        }
        let items = try MediaEnumerator.scan(folder).sorted { $0.name < $1.name }
        let image = try PreviewDecoder.decode(url: items[0].url, maxPixelSize: 32)
        let gate = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var startedBackgroundRead = false
        let pipeline = ThumbnailPipeline(maxPixelSize: 32, boundedDecode: { url, _ in
            if url.lastPathComponent == "1.jpg" {
                lock.withLock { startedBackgroundRead = true }
                gate.wait()
            }
            return ThumbnailResult(image: image.image, source: .full, bytesRead: 0)
        })
        defer { pipeline.setPaused(true); gate.signal() }
        pipeline.reset(items: items, prefetching: IndexSet(items.indices))
        pipeline.request(indices: [0], prefetchFrom: 1)
        XCTAssertTrue(spin { lock.withLock { startedBackgroundRead } })
        XCTAssertEqual(pipeline.wantedIndicesForTesting, [0])

        pipeline.request(indices: [2], prefetchFrom: 3)
        XCTAssertTrue(spin(seconds: 2) { pipeline.preview(at: 2) != nil },
                      "滚到新视口时，前一个预热任务还在等也能加载")
        XCTAssertTrue(spin(seconds: 2) { pipeline.preview(at: 4) != nil },
                      "视口就绪后逐张预热到末尾，不需要再滚一次")
        XCTAssertNil(pipeline.preview(at: 1), "旧视口被替换时，过时的预热任务不能发布")
    }

    func testNetworkPreviewStopsReadingInsideTheProvider() throws {
        let url = try writeJPEG(root.appendingPathComponent("slow.jpg"))
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(repeating: 0, count: 2 * 1024 * 1024))
        try handle.close()
        let lock = NSLock()
        var count = 0
        XCTAssertThrowsError(try PreviewDecoder.decodeNetwork(url: url, maxPixelSize: 128) {
            lock.withLock { count += 1; return count <= 3 }
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertGreaterThanOrEqual(count, 4)
    }

    func testNetworkDetailYieldsToExitAndDoesNotSpeculateBeforeFirstFrame() throws {
        let items = try MediaEnumerator.scan(library).filter(\.isPhoto)
        let pipeline = PreviewPipeline()
        let gate = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var reads: [URL: () -> Bool] = [:]
        let frame = try PreviewDecoder.decode(url: items[0].url, maxPixelSize: 128)
        pipeline.decodeNetwork = { url, _, needed in
            lock.withLock { reads[url] = needed }
            _ = gate.wait(timeout: .now() + 5)
            return frame
        }
        defer { pipeline.suspend(); gate.signal(); gate.signal() }
        pipeline.reset(items: items, displayable: IndexSet(items.indices), volume: .network)
        _ = pipeline.select(index: 0, pixels: 128, direction: 1)
        XCTAssertTrue(spin { lock.withLock { reads[items[0].url] != nil } })
        XCTAssertEqual(lock.withLock { reads.count }, 1)
        _ = pipeline.select(index: 3, pixels: 128, direction: 1)
        XCTAssertTrue(spin { lock.withLock { reads[items[3].url] != nil } })
        XCTAssertEqual(lock.withLock { reads[items[0].url]?() }, false)
        pipeline.reset(files: [])
        XCTAssertTrue(lock.withLock { reads.values.allSatisfy { !$0() } })
        // Two calls are still waiting inside the simulated share.
        pipeline.reset(items: items, displayable: IndexSet(items.indices), volume: .local)
        _ = pipeline.select(index: 5, pixels: 128, direction: 1, prefetchNeighbors: false)
        XCTAssertTrue(spin(seconds: 2) { pipeline.cachedPreview(index: 5) != nil })
    }

    func testFastNetworkStillWarmsOneNeighbourAndSuspensionCancelsIt() throws {
        let items = try MediaEnumerator.scan(library).filter(\.isPhoto)
        let frame = try PreviewDecoder.decode(url: items[0].url, maxPixelSize: 128)
        let pipeline = PreviewPipeline()
        let lock = NSLock()
        let gate = DispatchSemaphore(value: 0)
        var neighbour: (() -> Bool)?
        pipeline.decodeNetwork = { url, _, needed in
            if url != items[0].url {
                lock.withLock { neighbour = needed }
                _ = gate.wait(timeout: .now() + 3)
            }
            return frame
        }
        defer { gate.signal() }
        pipeline.reset(items: items, displayable: IndexSet(items.indices), volume: .network)
        _ = pipeline.select(index: 0, pixels: 128, direction: 1)
        XCTAssertTrue(spin { lock.withLock { neighbour?() == true } })
        XCTAssertTrue(pipeline.cachedPreview(index: 0) === frame)
        pipeline.suspend()
        XCTAssertEqual(lock.withLock { neighbour?() }, false)
    }

    func testNewOriginalDoesNotWaitForObsoleteForegroundDecode() throws {
        let gate = DispatchSemaphore(value: 0)
        let image = try PreviewDecoder.decode(url: library.appendingPathComponent("Photo1.jpg"), maxPixelSize: 32)
        let lock = NSLock(); var began = false
        let pipeline = PreviewPipeline(decode: { url, _ in
            if url.lastPathComponent == "0.jpg" {
                lock.lock(); began = true; lock.unlock(); gate.wait()
            }
            return image
        })
        defer { gate.signal(); pipeline.suspend() }
        pipeline.reset(files: (0..<8).map { root.appendingPathComponent("\($0).jpg") })
        _ = pipeline.select(index: 0, pixels: 64, direction: 1)
        XCTAssertTrue(spin { lock.lock(); defer { lock.unlock() }; return began })
        var displayed: Int?
        pipeline.onReady = { index, _ in displayed = index }
        _ = pipeline.select(index: 7, pixels: 64, direction: 1)
        XCTAssertTrue(spin(seconds: 2) { displayed == 7 })
    }

    func testRefreshKeepsSelectionAndDoesNotInvalidateUnchangedListing() throws {
        // 目录清单的保鲜期（默认 30 秒）会让"刚写进目录的文件"在紧接着的刷新里还看不到——这是
        // README 里写明的复用取舍，不是刷新语义的一部分。这条用例测的是刷新本身，所以先把保鲜期
        // 关掉（就是设置页那个开关的同一个 key），用完恢复。
        BrowserStorage.defaults.set(0, forKey: DirectoryIndexCache.freshnessKey)
        defer { BrowserStorage.defaults.removeObject(forKey: DirectoryIndexCache.freshnessKey) }
        let session = BrowserSession()
        session.load(library); XCTAssertTrue(spin { !session.isLoading })
        session.select(index: 5)
        let selected = session.currentURL; let revision = session.listingRevision
        session.refresh()
        XCTAssertEqual(session.currentURL, selected)
        XCTAssertTrue(spin { !session.isLoading })
        XCTAssertEqual(session.currentURL, selected)
        XCTAssertEqual(session.listingRevision, revision)
        let newFile = library.appendingPathComponent("new.jpg")
        try writeJPEG(newFile)
        session.refresh(); XCTAssertTrue(spin { !session.isLoading })
        XCTAssertNotNil(session.index(of: newFile)); XCTAssertEqual(session.currentURL, selected)
        session.load(root.appendingPathComponent("missing"))
        XCTAssertTrue(spin { !session.isLoading })
        XCTAssertNotNil(session.loadError); XCTAssertTrue(session.items.isEmpty)
    }

    @MainActor
    func testDetailFillsCanvasAndOnlyCompleteDoubleClickExits() throws {
        let session = BrowserSession()
        let detail = SinglePhotoViewController(session: session)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 920, height: 610),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentViewController = detail
        // Installing an unsized controller can replace NSWindow's initial content size.
        window.setContentSize(NSSize(width: 920, height: 610))
        window.orderFront(nil)
        detail.setThumbnailsAllowed(true)
        defer { detail.setThumbnailsAllowed(false); window.orderOut(nil) }
        session.load(library)
        XCTAssertTrue(spin { !session.isLoading })
        session.selectFirst()
        let item = try XCTUnwrap(session.current)
        detail.showSelection()
        window.layoutIfNeeded()
        let canvas = detail.canvas
        XCTAssertTrue(spin { detail.isShowing(item) })
        XCTAssertEqual(canvas.bounds.height, 610, accuracy: 0.5)
        XCTAssertEqual(canvas.frame.minY, detail.view.bounds.minY, accuracy: 0.5)
        XCTAssertEqual(canvas.frame.width, detail.view.bounds.width, accuracy: 0.5)
        canvas.setZoom(2)
        let snapshot = try XCTUnwrap(detail.transitionContent(for: item))
        XCTAssertEqual(snapshot.frame, canvas.imageFrame)
        XCTAssertTrue(snapshot.image === canvas.displayedImage)

        var exits = 0
        detail.onExitPreview = { exits += 1 }
        func click(_ kind: NSEvent.EventType, count: Int) throws -> NSEvent {
            let center = NSPoint(x: canvas.bounds.midX, y: canvas.bounds.midY)
            return try XCTUnwrap(NSEvent.mouseEvent(with: kind,
                location: canvas.convert(center, to: nil), modifierFlags: [], timestamp: 1,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: count, pressure: 1))
        }
        canvas.mouseUp(with: try click(.leftMouseUp, count: 2))
        canvas.mouseDown(with: try click(.leftMouseDown, count: 1))
        canvas.mouseUp(with: try click(.leftMouseUp, count: 1))
        XCTAssertEqual(exits, 0, "进入大图的抬键和普通单击均不应返回")
        canvas.mouseDown(with: try click(.leftMouseDown, count: 2))
        canvas.mouseUp(with: try click(.leftMouseUp, count: 2))
        XCTAssertEqual(exits, 1, "放大状态双击同样返回浏览层")
        detail.handleSpace()
        XCTAssertEqual(exits, 2, "静态大图空格直接返回")
        session.step(1)
        XCTAssertNil(detail.transitionContent(for: item), "换选择后不能再取前一张的转场图")
    }

    func testResizeAndVideoKeepNormalizedObservationCenter() throws {
        let canvas = ImageCanvas(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        let image = try PreviewDecoder.decode(url: library.appendingPathComponent("Photo1.jpg"), maxPixelSize: 512).image
        canvas.display(image); canvas.setZoom(3); canvas.moveImage(dx: 140, dy: -70)
        let center = canvas.observationCenter
        canvas.frame.size = CGSize(width: 1000, height: 750); canvas.layout()
        XCTAssertEqual(canvas.observationCenter.x, center.x, accuracy: 0.001)
        XCTAssertEqual(canvas.observationCenter.y, center.y, accuracy: 0.001)
        let player = AVPlayer()
        let url = root.appendingPathComponent("test.mov")
        canvas.displayVideo(player: player, size: CGSize(width: 1920, height: 1080), url: url)
        canvas.setZoom(2); canvas.moveImage(dx: 100, dy: 80)
        let frame = canvas.imageFrame
        player.play(); player.pause()
        canvas.displayVideo(player: player, size: CGSize(width: 1920, height: 1080), url: url)
        XCTAssertEqual(canvas.imageFrame, frame)
        XCTAssertEqual(canvas.zoom, 2)
    }

    func testCachePublishesFirstFileRetainsGeometryAndAlpha() throws {
        let context = CGContext(data: nil, width: 40, height: 60, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(NSColor.red.cgColor); context.fill(CGRect(x: 10, y: 10, width: 20, height: 40))
        let image = context.makeImage()!
        let cache = ThumbnailCache(root: root.appendingPathComponent("cache"))
        let url = library.appendingPathComponent("Transparent.png")
        try XCTUnwrap(ThumbnailCache.encode(image)).write(to: url)
        let stamp = ThumbnailCache.stamp(of: url)
        cache.store(.init(url: url, pixelSize: 60, image: image, stamp: stamp,
                          sourceDimensions: (4000, 6000)))
        cache.flush()
        let hit = try XCTUnwrap(cache.image(for: .init(url: url, pixelSize: 60)))
        XCTAssertEqual(hit.sourceDimensions?.height, 6000)
        XCTAssertEqual(fingerprint(hit.image)[3], 0, "Transparent border must survive disk roundtrip")

        let jpeg = library.appendingPathComponent("Photo1.jpg")
        let jpegStamp = ThumbnailCache.stamp(of: jpeg)
        let jpegKey = ThumbnailCache.Key(url: jpeg, pixelSize: 60, stamp: jpegStamp)
        cache.store(.init(url: jpeg, pixelSize: 60, image: image,
                          stamp: jpegStamp))
        cache.flush()
        XCTAssertNil(cache.image(for: jpegKey), "JPEG 来源的旧透明缩略图应视为缓存未命中")
        let complete = try ThumbnailDecoder.decode(url: jpeg, maxPixelSize: 60).image
        cache.store(.init(url: jpeg, pixelSize: 60, image: complete,
                          stamp: jpegStamp))
        cache.flush()
        let repaired = try XCTUnwrap(cache.image(for: jpegKey))
        XCTAssertEqual(fingerprint(repaired.image)[3], 255)
    }

    /// 右键菜单的现状：选中项那一套给 README 列出的文件操作，空白处那一套给新建文件夹与粘贴。
    ///
    /// 这条用例原名 `testReadOnlyMenusHaveNoSourceMutationCommands`，断言"菜单里不许有写操作"——
    /// 那是应用还是只读浏览器时的契约。剪切／拷贝／粘贴／删除已经按用户要求自己实现（README
    /// 「文件操作」一节），旧断言不再成立，于是改成断言现在这套动作一个不少。
    func testContextMenusOfferTheDocumentedOperations() throws {
        let browser = BrowserController()
        browser.session.load(library); XCTAssertTrue(spin { !browser.session.isLoading })
        browser.session.selectFirst()
        let item = try XCTUnwrap(browser.session.current, "主动选中照片后应能打开文件菜单")
        let menu = MediaContextMenu.make(browser: browser, clickedItem: item)
        let titles = menu.items.map(\.title)
        XCTAssertEqual(titles.filter { $0 == "打开" }.count, 1)
        XCTAssertFalse(titles.contains("在大图中打开"), "应用内预览已由「打开」接管")
        for expected in ["打开", "打开方式", "剪切", "拷贝", "重新命名…",
                         "移到废纸篓", "显示简介", "快速查看", "在访达中显示"] {
            XCTAssertTrue(titles.contains(expected), "选中项的菜单缺少「\(expected)」")
        }
        let background = MediaContextMenu.make(browser: browser, clickedItem: nil).items.map(\.title)
        XCTAssertTrue(background.contains("新建文件夹"), "空白处右键应当能新建文件夹")
        XCTAssertTrue(background.contains("粘贴项目"), "空白处右键应当能粘贴")
        XCTAssertTrue(background.contains("显示简介"), "空白处右键应当能查看当前文件夹简介")
    }

    @MainActor
    func testOpenWithPopulatesAsynchronouslyWithoutMovingTheTrackedCommand() throws {
        let browser = BrowserController()
        browser.session.load(library)
        XCTAssertTrue(spin { !browser.session.isLoading })
        let photo = try XCTUnwrap(browser.session.items.first(where: { $0.isPhoto }))
        browser.session.select(photo.url)
        func submenu() throws -> NSMenu {
            let menu = MediaContextMenu.make(browser: browser, clickedItem: photo)
            return try XCTUnwrap(menu.item(withTitle: L("打开方式"))?.submenu)
        }
        let tracking = try submenu()
        let ordinary = try submenu()
        let other = try XCTUnwrap(tracking.item(at: 0))
        XCTAssertEqual(other.action, #selector(BrowserController.openWithOtherApplication))
        XCTAssertEqual(tracking.numberOfItems, 1)
        tracking.delegate?.menuWillOpen?(tracking)
        XCTAssertTrue(spin { tracking.numberOfItems > 1 && ordinary.numberOfItems > 1 })
        XCTAssertTrue(tracking.item(at: 0) === other)
        XCTAssertEqual(ordinary.items.last?.action, other.action)
        XCTAssertEqual(ordinary.items.first?.action, #selector(BrowserController.openWithApplication(_:)))
        XCTAssertEqual(tracking.items.compactMap { $0.representedObject as? URL },
                       ordinary.items.compactMap { $0.representedObject as? URL })
        tracking.delegate?.menuDidClose?(tracking)
    }

    @MainActor
    func testCompletedLookupCannotReplaceAnApplicationPickedBeforeDelivery() throws {
        let browser = BrowserController()
        browser.session.load(library)
        XCTAssertTrue(spin { !browser.session.isLoading })
        let photo = try XCTUnwrap(browser.session.items.first(where: { $0.isPhoto }))
        let info = FileInfoWindowController()
        defer { info.closeForTesting() }
        var deliver: FileInfoWindowController.ApplicationCompletion?
        info.applicationLookup = { _, completion in
            deliver = completion
            let completed = BlockOperation {}
            completed.start() // 结果已排入主队列，此时 cancel() 不会改变 isCancelled。
            return completed
        }
        info.show(items: [photo], directory: library, browser: browser)
        let chosen = URL(fileURLWithPath: "/System/Applications/Preview.app", isDirectory: true)
        info.selectOrInsertCustomApplication(chosen)
        let finish = try XCTUnwrap(deliver)
        finish([.init(url: library, name: "Late", icon: nil, isDefault: true)])
        XCTAssertEqual(info.openWithAppURLsForTesting, [chosen])
        XCTAssertTrue(info.canChangeAllDefaultAppForTesting)
    }

    @MainActor
    func testOpenWithCannotPublishIntoAnotherFileInfoPanel() throws {
        let browser = BrowserController()
        browser.session.load(library)
        XCTAssertTrue(spin { !browser.session.isLoading })
        let photo = try XCTUnwrap(browser.session.items.first(where: { $0.isPhoto }))
        let info = FileInfoWindowController()
        let pending = BlockOperation()
        var deliver: FileInfoWindowController.ApplicationCompletion?
        info.applicationLookup = { _, completion in
            deliver = completion
            return pending
        }
        defer { info.closeForTesting() }
        info.show(items: [photo], directory: library, browser: browser)
        XCTAssertTrue(info.openWithAppURLsForTesting.isEmpty)
        info.showCurrentDirectory(library, items: browser.session.items, volume: .local, browser: browser)
        XCTAssertTrue(pending.isCancelled)
        // 即使不可中断的系统查询在取消后仍返回，也不能给文件夹套上旧照片的默认应用。
        let finish = try XCTUnwrap(deliver)
        finish([.init(url: library, name: "Late", icon: nil, isDefault: true)])
        XCTAssertTrue(info.openWithSectionHiddenForTesting)
        XCTAssertTrue(info.openWithAppURLsForTesting.isEmpty)
        XCTAssertNil(info.targetUTTypeForTesting)
        XCTAssertFalse(info.canChangeAllDefaultAppForTesting)
    }

    func testCopyOverridesPendingCutWritesThreePasteboardFormatsAndRespectsExternalClipboard() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let clipboard = FileClipboard(pasteboard: pasteboard)
        let first = library.appendingPathComponent("Photo1.jpg").standardizedFileURL
        let second = library.appendingPathComponent("Photo2.JPEG").standardizedFileURL
        let external = library.appendingPathComponent("Photo3.jpg").standardizedFileURL

        clipboard.cut([first])
        XCTAssertEqual(clipboard.pending.urls.map(\.standardizedFileURL), [first])
        XCTAssertTrue(clipboard.pending.move, "剪切应标记为移动")

        clipboard.copy([second])
        XCTAssertEqual(clipboard.pending.urls.map(\.standardizedFileURL), [second],
                       "先剪切再拷贝后，待粘贴项必须更新为刚拷贝的文件")
        XCTAssertFalse(clipboard.pending.move, "先剪切再拷贝后，粘贴不能再把旧文件移走")

        let item = try XCTUnwrap(pasteboard.pasteboardItems?.first)
        XCTAssertNotNil(item.string(forType: .fileURL))
        XCTAssertEqual(pasteboard.propertyList(forType: NSPasteboard.PasteboardType("NSFilenamesPboardType")) as? [String],
                       [second.path])
        XCTAssertEqual(item.string(forType: .string), second.path)

        // 模拟外部应用（如访达）随后改写了剪贴板：内部旧记录应当让位给外部新内容。
        pasteboard.clearContents()
        pasteboard.writeObjects([external as NSURL])
        XCTAssertEqual(clipboard.pending.urls.map(\.standardizedFileURL), [external])
        XCTAssertFalse(clipboard.pending.move)

        clipboard.cut([first])
        clipboard.clear()
        XCTAssertTrue(clipboard.isEmpty, "剪切粘贴清空后，不应继续把旧路径留在剪贴板里重复粘贴")
    }
    private func makeVideo() throws -> URL {
        let url = root.appendingPathComponent("video.mp4")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 320, AVVideoHeightKey: 180
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
            sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
                                          kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 180])
        writer.add(input); XCTAssertTrue(writer.startWriting()); writer.startSession(atSourceTime: .zero)
        for frame in 0..<24 {
            XCTAssertTrue(spin { input.isReadyForMoreMediaData })
            var buffer: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(adaptor.pixelBufferPool), &buffer), kCVReturnSuccess)
            let pixels = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            memset(CVPixelBufferGetBaseAddress(pixels), 128, CVPixelBufferGetDataSize(pixels))
            CVPixelBufferUnlockBaseAddress(pixels, [])
            XCTAssertTrue(adaptor.append(pixels, withPresentationTime: CMTime(value: Int64(frame), timescale: 12)))
        }
        input.markAsFinished()
        let done = expectation(description: "video fixture encoded")
        writer.finishWriting { done.fulfill() }
        wait(for: [done], timeout: 10)
        XCTAssertEqual(writer.status, .completed)
        return url
    }

    private func makeSilentAudio() throws -> URL {
        let sound = root.appendingPathComponent("silence.wav")
        try autoreleasepool {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160000))
            buffer.frameLength = buffer.frameCapacity
            let channel = try XCTUnwrap(buffer.floatChannelData?[0])
            channel.initialize(repeating: 0, count: Int(buffer.frameLength))
            let file = try AVAudioFile(forWriting: sound, settings: format.settings)
            try file.write(from: buffer)
        }
        return sound
    }

    @MainActor
    func testVideoFollowsTouchBeforeReleaseButAudioWaitsAndCancelledPageKeepsPlayer() throws {
        let movie = try makeVideo()
        let next = try writeJPEG(root.appendingPathComponent("z-still.jpg"))
        let sound = try makeSilentAudio()
        let b = BrowserController()
        let window = try XCTUnwrap(b.window)
        window.setFrame(NSRect(x: 70, y: 30, width: 1180, height: 760), display: false)
        window.makeKeyAndOrderFront(nil)
        defer { b.stopMediaTasks(); window.orderOut(nil) }
        b.swipeTrackingEnabled = { true }
        b.open(root)
        XCTAssertTrue(spin { !b.scanning })
        b.session.select(movie)
        b.openSelection()
        let detail = b.singleControllerForTesting
        let ui = detail.playbackControlsForTesting
        for url in [movie, sound] {
            if url != movie { b.session.select(url) }
            XCTAssertTrue(spin { detail.playerForTesting?.currentItem?.status == .readyToPlay &&
                b.detailTransitionForTesting == nil && ui.slider.isEnabled })
            window.layoutIfNeeded()
            let player = try XCTUnwrap(detail.playerForTesting)
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
            if url == movie {
                XCTAssertTrue(player.isMuted)
                XCTAssertGreaterThan(player.rate, 0)
                XCTAssertTrue(detail.togglePlayback())
                player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
                XCTAssertTrue(spin { player.currentTime().seconds < 0.01 })
                player.currentItem?.add(output)
            } else {
                XCTAssertFalse(player.isMuted)
                XCTAssertTrue(ui.mute.isHidden)
                XCTAssertEqual(player.rate, 0)
            }
            let e = SampleGesture()
            let bar = ui.slider
            let start = bar.convert(CGPoint(x: bar.bounds.midX, y: bar.bounds.midY), to: nil)
            let away = b.canvas.convert(CGPoint(x: b.canvas.bounds.midX, y: b.canvas.bounds.midY), to: nil)
            let seeks = detail.seekCountForTesting
            e.point = start
            e.x = bar.bounds.width * 0.25
            window.sendEvent(e)
            e.point = away
            e.stagePhase = .changed
            for _ in 0..<24 { e.x = bar.bounds.width * 0.015; window.sendEvent(e) }
            let target = bar.maxValue * 0.61
            XCTAssertEqual(bar.doubleValue, target, accuracy: 0.01)
            XCTAssertEqual(ui.elapsed.stringValue, url == movie ? "0:01" : "0:06")
            XCTAssertEqual(b.session.currentURL, url)
            if url == movie {
                var frameTime = CMTime.invalid
                XCTAssertTrue(spin(seconds: 2) {
                    let now = player.currentTime()
                    guard abs(now.seconds - target) < 0.02, output.hasNewPixelBuffer(forItemTime: now),
                          output.copyPixelBuffer(forItemTime: now, itemTimeForDisplay: &frameTime) != nil
                    else { return false }
                    return abs(frameTime.seconds - target) < 1.0 / 12 + 0.01
                }, "手指还在进度条上时就应解出目标帧")
                XCTAssertTrue((1...2).contains(detail.seekCountForTesting - seeks))
                player.currentItem?.remove(output)
            } else {
                RunLoop.main.run(until: Date().addingTimeInterval(0.30))
                XCTAssertEqual(player.currentTime().seconds, 0, accuracy: 0.01)
                XCTAssertEqual(detail.seekCountForTesting, seeks)
            }
            XCTAssertTrue(detail.isScrubbingTimeline)
            XCTAssertEqual(bar.doubleValue, target, accuracy: 0.01)
            let heldSeeks = detail.seekCountForTesting
            e.stagePhase = .ended; e.x = 0
            window.sendEvent(e)
            XCTAssertFalse(detail.isScrubbingTimeline)
            XCTAssertEqual(detail.seekCountForTesting, url == movie ? heldSeeks : seeks + 1)
            e.stagePhase = []; e.inertia = .began; e.x = -900
            window.sendEvent(e)
            e.inertia = .ended
            window.sendEvent(e)
            XCTAssertTrue(spin { abs(player.currentTime().seconds - target) < 0.1 })
            XCTAssertEqual(player.rate, 0)
            XCTAssertEqual(b.session.currentURL, url)
            e.point = start; e.inertia = []; e.stagePhase = .began
            window.sendEvent(e)
            XCTAssertEqual(bar.doubleValue, 0)
            e.stagePhase = .cancelled
            window.sendEvent(e)
            XCTAssertEqual(bar.doubleValue, target, accuracy: 0.1)
            if url == movie {
                XCTAssertTrue(spin { !detail.videoScrubActiveForTesting &&
                    abs(player.currentTime().seconds - target) < 0.02 })
                XCTAssertEqual(detail.seekCountForTesting, heldSeeks + 2, "移到零点和取消恢复各一次")
            } else {
                XCTAssertEqual(detail.seekCountForTesting, seeks + 1)
            }
            e.stagePhase = .began
            e.point = away
            e.x = -250
            window.sendEvent(e)
            XCTAssertTrue(detail.pager.isTracking, "音频没有画布像素也能翻向相邻照片")
            XCTAssertTrue(detail.playerForTesting === player)
            e.stagePhase = .cancelled
            window.sendEvent(e)
            XCTAssertTrue(spin { detail.pager.offset == 0 })
            XCTAssertTrue(detail.playerForTesting === player)
            XCTAssertEqual(player.currentTime().seconds, target, accuracy: 0.1)
            XCTAssertEqual(player.rate, 0)
        }
        let old = detail.seekCountForTesting
        let scrub = SampleGesture()
        scrub.point = ui.slider.convert(CGPoint(x: 15, y: 12), to: nil)
        scrub.x = 95
        window.sendEvent(scrub)
        XCTAssertTrue(detail.isScrubbingTimeline)
        b.session.select(next)
        scrub.stagePhase = .ended
        window.sendEvent(scrub)
        XCTAssertEqual(detail.seekCountForTesting, old)
        XCTAssertFalse(detail.isScrubbingTimeline)
        XCTAssertNil(detail.playerForTesting)
        XCTAssertEqual(b.session.currentURL, next)
    }

    @MainActor
    func testVideoTransportResizesAndSeeksWhilePaused() throws {
        let video = try makeVideo()
        let session = BrowserSession()
        let controller = SinglePhotoViewController(session: session)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 620),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentViewController = controller
        window.orderFront(nil)
        controller.setThumbnailsAllowed(true)
        defer {
            controller.setThumbnailsAllowed(false)
            window.orderOut(nil)
        }
        session.load(root)
        XCTAssertTrue(spin { !session.isLoading })
        session.select(video)
        controller.showSelection()
        XCTAssertTrue(spin { controller.playerForTesting?.currentItem?.status == .readyToPlay })
        let player = try XCTUnwrap(controller.playerForTesting)
        let ui = controller.playbackControlsForTesting
        XCTAssertFalse(ui.bar.isHidden)
        XCTAssertTrue(player.isMuted)
        XCTAssertTrue(controller.togglePlayback())
        XCTAssertEqual(player.rate, 0)
        XCTAssertTrue(spin { !ui.mute.isEnabled })
        XCTAssertEqual(ui.mute.toolTip, L("无音轨"))
        XCTAssertEqual(ui.elapsed.stringValue, "0:00")
        XCTAssertEqual(ui.total.stringValue, "0:02")
        for width in [1100, 780, 430, 320, 1100, 1500] {
            window.setContentSize(NSSize(width: width, height: 440))
            window.layoutIfNeeded()
            let bar = ui.bar.convert(ui.bar.bounds, to: controller.canvas)
            let canvas = controller.canvas.bounds
            let expected = min(860, canvas.width - 32, max(420, canvas.width * 0.72))
            XCTAssertEqual(bar.width, expected, accuracy: 1)
            XCTAssertEqual(bar.midX, canvas.midX, accuracy: 1)
            XCTAssertEqual(bar.height, 48, accuracy: 1)
            XCTAssertTrue(canvas.contains(bar))
            XCTAssertGreaterThanOrEqual(ui.button.bounds.width, 40)
            XCTAssertGreaterThanOrEqual(ui.button.bounds.height, 40)
            XCTAssertGreaterThan(ui.slider.bounds.width, canvas.width > 1000 ? 550 : 96)
            XCTAssertFalse(ui.mute.isHidden)
            XCTAssertGreaterThanOrEqual(ui.mute.bounds.width, 40)
            let frames = [ui.button, ui.elapsed, ui.slider, ui.total, ui.mute].map { $0.convert($0.bounds, to: ui.bar) }
            for (i, frame) in frames.enumerated() {
                XCTAssertTrue(ui.bar.bounds.contains(frame), "控件 \(i) 的位置 \(frame) 超出播放条 \(ui.bar.bounds)")
            }
            for (left, right) in zip(frames, frames.dropFirst()) {
                XCTAssertLessThanOrEqual(left.maxX, right.minX)
            }
        }
        ui.slider.doubleValue = 1.15
        XCTAssertTrue(ui.slider.sendAction(ui.slider.action, to: ui.slider.target))
        XCTAssertEqual(ui.elapsed.stringValue, "0:01")
        XCTAssertTrue(spin { abs(player.currentTime().seconds - 1.15) < 0.1 })
        XCTAssertEqual(player.rate, 0)
        ui.button.performClick(nil)
        XCTAssertTrue(spin { player.rate > 0 })
        ui.button.performClick(nil)
        XCTAssertEqual(player.rate, 0)
        session.setSelection([])
        controller.showSelection()
        XCTAssertTrue(ui.bar.isHidden)
    }

    @MainActor
    func testClosingAndReopeningPausesVideoWithoutLosingThePlaybackPosition() throws {
        let movie = try makeVideo()
        let b = BrowserController()
        b.showWindow(nil)
        defer { b.window?.orderOut(nil) }
        b.open(root)
        XCTAssertTrue(spin { !b.scanning })
        b.session.select(movie)
        b.openSelection()
        let detail = b.singleControllerForTesting
        XCTAssertTrue(spin { detail.playerForTesting?.currentItem?.status == .readyToPlay })
        let player = try XCTUnwrap(detail.playerForTesting)
        XCTAssertTrue(player.isMuted)
        XCTAssertTrue(spin { player.currentTime().seconds > 0.2 })
        b.stopMediaTasks()
        b.window?.orderOut(nil)
        let time = player.currentTime().seconds
        XCTAssertEqual(player.rate, 0)
        b.showWindow(nil)
        XCTAssertTrue(spin { !b.scanning })
        XCTAssertTrue(player === detail.playerForTesting)
        XCTAssertEqual(player.currentTime().seconds, time, accuracy: 0.05)
        XCTAssertEqual(player.rate, 0)
        b.goBack()
        XCTAssertNil(detail.playerForTesting)
    }

    func testVideoAutoplaysMutedAndPlaybackSeekingAndEndKeepTheView() throws {
        let url = try makeVideo()
        let session = BrowserSession()
        let controller = SinglePhotoViewController(session: session)
        _ = controller.view
        controller.canvas.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        controller.setThumbnailsAllowed(true)
        session.load(root); XCTAssertTrue(spin { !session.isLoading }); session.select(url)
        let video = try XCTUnwrap(session.current)
        let poster = try PreviewDecoder.decode(url: library.appendingPathComponent("Photo1.jpg"), maxPixelSize: 320).image
        controller.backdropProvider = { _, requested in requested == video ? poster : nil }
        controller.onExitPreview = { XCTFail("视频的空格只控制播放，不能关闭详情") }
        controller.showSelection()
        controller.handleSpace() // While the AVAsset is still loading.
        XCTAssertTrue(try XCTUnwrap(controller.transitionContent(for: video)).image === poster)
        XCTAssertTrue(spin { controller.playerForTesting?.currentItem?.status == .readyToPlay })
        let player = try XCTUnwrap(controller.playerForTesting)
        XCTAssertTrue(player.isMuted, "打开视频必须先静音")
        XCTAssertGreaterThan(player.rate, 0, "进入视频后应自动播放")
        controller.canvas.setZoom(2); controller.canvas.moveImage(dx: 110, dy: 60)
        let frame = controller.canvas.imageFrame
        XCTAssertTrue(spin { player.currentTime().seconds > 0.1 })
        XCTAssertTrue(controller.togglePlayback())
        XCTAssertEqual(player.rate, 0)
        player.seek(to: CMTime(seconds: 1, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        XCTAssertTrue(spin { player.currentTime().seconds > 0.8 })
        XCTAssertEqual(controller.canvas.imageFrame, frame)
        _ = controller.togglePlayback()
        XCTAssertTrue(spin(seconds: 5) { player.rate == 0 && player.currentTime().seconds > 1.7 })
        XCTAssertEqual(controller.canvas.imageFrame, frame)
        _ = controller.togglePlayback()
        XCTAssertTrue(spin { player.rate > 0 && player.currentTime().seconds < 1 })
        XCTAssertEqual(controller.canvas.imageFrame, frame)
        let transition = try XCTUnwrap(controller.transitionContent(for: video))
        XCTAssertEqual(transition.frame, frame)
        XCTAssertTrue(transition.image === poster)
        controller.setThumbnailsAllowed(false)
        XCTAssertEqual(player.rate, 0)
        XCTAssertNil(controller.playerForTesting)
        XCTAssertNil(controller.canvas.displayedURL)
    }

    @MainActor
    func testZoomUpgradeKeepsSharpFrameAndNextPhotoStartsAtFitResolution() throws {
        let session = BrowserSession()
        session.load(library)
        XCTAssertTrue(spin { !session.isLoading })
        session.selectFirst()
        let first = try XCTUnwrap(session.currentURL)
        let sharp = try PreviewDecoder.decode(url: first, maxPixelSize: 1000)
        let small = try PreviewDecoder.resize(image: sharp.image, maxPixelSize: 64)
        let lock = NSLock()
        let gate = DispatchSemaphore(value: 0)
        var requests: [(URL, Int)] = []
        let pipeline = PreviewPipeline { url, pixels in
            lock.withLock { requests.append((url, pixels)) }
            if pixels > 4000 { _ = gate.wait(timeout: .now() + 3) }
            return sharp
        }
        pipeline.setMemoryPressure(.warning) // Keep the next photo cold.
        let controller = SinglePhotoViewController(session: session, pipeline: pipeline)
        controller.backdropProvider = { _, _ in small.image }
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 900, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentViewController = controller
        // Installing the standalone controller adopts its initial fitting size.
        // Size the test window after installation, like the real window shell.
        window.setContentSize(NSSize(width: 900, height: 600))
        window.orderBack(nil)
        defer { gate.signal(); controller.setThumbnailsAllowed(false); window.orderOut(nil) }
        window.layoutIfNeeded()
        XCTAssertEqual(controller.canvas.bounds.size, CGSize(width: 900, height: 600))
        controller.setThumbnailsAllowed(true)
        controller.showSelection()
        XCTAssertTrue(spin { controller.canvas.displayedImage === sharp.image })
        let fit = try XCTUnwrap(lock.withLock { requests.first?.1 })
        let edge = max(controller.canvas.bounds.width, controller.canvas.bounds.height) * window.backingScaleFactor
        XCTAssertEqual(fit, Int(ceil(edge / 256)) * 256)
        controller.canvas.setZoom(8)
        XCTAssertTrue(spin { lock.withLock { requests.contains { $0.1 > 4000 } } })
        XCTAssertTrue(controller.canvas.displayedImage === sharp.image, "高分辨率请求在途时不能换回小图")
        XCTAssertEqual(controller.canvas.zoom, 8)
        session.step(1)
        controller.showSelection()
        XCTAssertEqual(controller.canvas.zoom, 1)
        XCTAssertEqual(controller.canvas.displayedURL, session.currentURL)
        gate.signal()
        XCTAssertTrue(spin { controller.canvas.displayedImage === sharp.image })
        let nextSize = lock.withLock { requests.first(where: { $0.0 != first })?.1 }
        XCTAssertEqual(nextSize, fit)
        XCTAssertEqual(controller.canvas.displayedURL, session.currentURL)
    }

    func testWarmDetailMovesWithVersionAndNeverFollowsAReusedIndex() throws {
        let images = Array(try MediaEnumerator.scan(library).filter(\.isPhoto).prefix(3))
        XCTAssertEqual(images.count, 3)
        let pipeline = PreviewPipeline()
        defer { pipeline.suspend() }
        pipeline.reset(items: images, displayable: IndexSet(images.indices))
        _ = pipeline.select(index: 0, pixels: 320, direction: 1)
        XCTAssertTrue(spin { pipeline.cachedPreview(index: 1) != nil && pipeline.cachedPreview(index: 2) != nil })
        let second = try XCTUnwrap(pipeline.cachedPreview(index: 1))
        let third = try XCTUnwrap(pipeline.cachedPreview(index: 2))
        pipeline.reset(items: [images[1], images[2]], displayable: [0, 1])
        XCTAssertTrue(pipeline.select(index: 0, pixels: 320, direction: 1) === second)
        XCTAssertTrue(pipeline.cachedPreview(index: 1) === third)
        XCTAssertNil(pipeline.cachedPreview(index: 2))
        XCTAssertNil(pipeline.select(index: 0, pixels: 1024, direction: 1))
        let item = images[1]
        let replaced = MediaItem(url: item.url, name: item.name, kind: item.kind, isDirectory: false,
                                 size: item.size, modified: item.modified, created: item.created,
                                 fileID: item.fileID &+ 1)
        pipeline.reset(items: [images[2], replaced], displayable: [0, 1])
        XCTAssertTrue(pipeline.select(index: 0, pixels: 320, direction: -1) === third)
        XCTAssertNil(pipeline.cachedPreview(index: 1))
        pipeline.reset(files: [images[2].url])
        XCTAssertNil(pipeline.select(index: 0, pixels: 320, direction: 1))
    }

    func testFailedPrefetchCannotPoisonTheFirstForegroundRead() throws {
        let frame = try PreviewDecoder.decode(url: library.appendingPathComponent("Photo1.jpg"), maxPixelSize: 80)
        let lock = NSLock()
        var attempts = 0
        let pipeline = PreviewPipeline { url, _ in
            if url.lastPathComponent == "1.jpg", lock.withLock({ attempts += 1; return attempts == 1 }) {
                throw CocoaError(.fileReadUnknown)
            }
            return frame
        }
        defer { pipeline.suspend() }
        pipeline.reset(files: (0..<3).map { root.appendingPathComponent("\($0).jpg") })
        _ = pipeline.select(index: 0, pixels: 80, direction: 1)
        // 后台单路，第二张邻图完成意味着第一张失败已回到主队列。
        XCTAssertTrue(spin { pipeline.cachedPreview(index: 2) != nil })
        XCTAssertEqual(lock.withLock { attempts }, 1)
        XCTAssertNil(pipeline.failure(index: 1, pixels: 80))
        _ = pipeline.select(index: 1, pixels: 80, direction: 1)
        XCTAssertTrue(spin { pipeline.cachedPreview(index: 1) === frame })
        XCTAssertEqual(lock.withLock { attempts }, 2)
    }

    func testLeavingAndReopeningDetailRetriesATransientReadFailure() throws {
        let file = library.appendingPathComponent("Photo1.jpg")
        let frame = try PreviewDecoder.decode(url: file, maxPixelSize: 80)
        let lock = NSLock()
        var calls = 0
        let pipeline = PreviewPipeline { _, _ in
            let attempt = lock.withLock { calls += 1; return calls }
            if attempt == 1 { throw CocoaError(.fileReadUnknown) }
            return frame
        }
        pipeline.reset(files: [file])
        _ = pipeline.select(index: 0, pixels: 80, direction: 1)
        XCTAssertTrue(spin { pipeline.failure(index: 0, pixels: 80) != nil })
        pipeline.suspend()
        _ = pipeline.select(index: 0, pixels: 80, direction: 1)
        XCTAssertTrue(spin { pipeline.cachedPreview(index: 0) === frame })
        XCTAssertEqual(lock.withLock { calls }, 2)
    }

    func testColdSelectionCannotShowPreviousFileUnderNewName() throws {
        // 读不出来的文件必须在枚举**之前**就位：目录清单有保鲜期（README 写明这是现有复用策略
        // 的取舍），刚写进目录的文件可能还不在清单里，那时 `select` 不会选中它，这条用例测的
        // 就不是"选到一张读不出来的图"了。名字排在照片后面，免得它成了目录里第一张可显示的图。
        let broken = library.appendingPathComponent("zz-broken.jpg")
        try Data("not an image".utf8).write(to: broken)
        let session = BrowserSession()
        let controller = SinglePhotoViewController(session: session)
        _ = controller.view
        session.load(library); XCTAssertTrue(spin { !session.isLoading })
        session.selectFirst()
        controller.showSelection()
        XCTAssertTrue(spin { controller.canvas.displayedImage != nil })
        session.select(broken)
        XCTAssertEqual(session.current?.url, broken, "应当选中那张读不出来的文件")
        controller.showSelection()
        XCTAssertNil(controller.canvas.displayedImage, "换到读不出来的文件后不能还显示上一张")
        XCTAssertNil(controller.canvas.displayedURL)
    }

    func testDiskCacheLatencySample() throws {
        let url = try writeJPEG(root.appendingPathComponent("benchmark.jpg"), width: 4000, height: 3000)
        let stamp = ThumbnailCache.stamp(of: url)
        let cache = ThumbnailCache(root: root.appendingPathComponent("benchmark-cache"))
        let preview = try ThumbnailDecoder.decode(url: url, maxPixelSize: 1024)
        cache.store(.init(url: url, pixelSize: 1024, image: preview.image, stamp: stamp))
        cache.flush()
        let key = ThumbnailCache.Key(url: url, pixelSize: 1024)
        let done = expectation(description: "cache reads")
        DispatchQueue.global(qos: .userInitiated).async {
            var samples: [Double] = []
            for _ in 0..<100 {
                let start = ProcessInfo.processInfo.systemUptime
                XCTAssertNotNil(cache.image(for: key))
                samples.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
            }
            samples.sort()
            print("CACHE_READ_MS p50=\(samples[49]) p95=\(samples[94]) p99=\(samples[98]) n=100 edge=1024 local=warm")
            done.fulfill()
        }
        wait(for: [done], timeout: 20)
    }

    /// 构造带真实 TIFF IFD0 + SubIFD1 结构的合成 DNG（支持头部 IFD0 与尾部 IFD0 两种相机/Lightroom 布局）。
    private func writeSyntheticOrientedDNG(to url: URL, previewJPEG: Data, orientation: UInt16,
                                           tailIFD: Bool) throws {
        func u16(_ v: UInt16) -> Data {
            var le = v.littleEndian
            return Data(bytes: &le, count: 2)
        }
        func u32(_ v: UInt32) -> Data {
            var le = v.littleEndian
            return Data(bytes: &le, count: 4)
        }
        func entry(tag: UInt16, type: UInt16, count: UInt32, value: Data) -> Data {
            precondition(value.count == 4)
            var d = Data()
            d.append(u16(tag)); d.append(u16(type)); d.append(u32(count)); d.append(value)
            return d
        }
        func buildSubIFD(jpegOffset: UInt32, jpegLength: UInt32) -> Data {
            var sub = Data()
            sub.append(u16(4))
            sub.append(entry(tag: 0x00FE, type: 4, count: 1, value: u32(1))) // NewSubfileType = reduced
            sub.append(entry(tag: 0x0103, type: 3, count: 1, value: u16(7) + u16(0))) // Compression = JPEG
            sub.append(entry(tag: 0x0201, type: 4, count: 1, value: u32(jpegOffset)))
            sub.append(entry(tag: 0x0202, type: 4, count: 1, value: u32(jpegLength)))
            sub.append(u32(0))
            return sub
        }
        func buildRootIFD(subIFDOffset: UInt32) -> Data {
            var ifd0 = Data()
            ifd0.append(u16(5))
            ifd0.append(entry(tag: 0x0100, type: 4, count: 1, value: u32(6000))) // ImageWidth
            ifd0.append(entry(tag: 0x0101, type: 4, count: 1, value: u32(4000))) // ImageLength
            ifd0.append(entry(tag: 0x010F, type: 2, count: 4, value: Data("SNY\0".utf8))) // Make
            ifd0.append(entry(tag: 0x0112, type: 3, count: 1, value: u16(orientation) + u16(0)))
            ifd0.append(entry(tag: 0x014A, type: 4, count: 1, value: u32(subIFDOffset))) // SubIFDs
            ifd0.append(u32(0))
            return ifd0
        }

        var blob = Data([0x49, 0x49, 0x2A, 0x00]) // II*\0
        if !tailIFD {
            let ifd0Offset: UInt32 = 8
            let subOffset: UInt32 = ifd0Offset + 66
            let jpegOffset: UInt32 = 200 * 1024
            blob.append(u32(ifd0Offset))
            let ifd0 = buildRootIFD(subIFDOffset: subOffset)
            let sub = buildSubIFD(jpegOffset: jpegOffset, jpegLength: UInt32(previewJPEG.count))
            blob.append(ifd0)
            blob.append(sub)
            blob.append(Data(repeating: 0x5A, count: Int(jpegOffset) - blob.count))
            blob.append(previewJPEG)
            blob.append(Data(repeating: 0x5A, count: 3 * 1024 * 1024))
        } else {
            let jpegOffset: UInt32 = 240 * 1024
            let sensorPadding = 3 * 1024 * 1024
            let ifd0Offset = UInt32(Int(jpegOffset) + previewJPEG.count + sensorPadding)
            let subOffset = ifd0Offset + 66
            blob.append(u32(ifd0Offset))
            blob.append(Data(repeating: 0x5A, count: Int(jpegOffset) - blob.count))
            blob.append(previewJPEG)
            blob.append(Data(repeating: 0x5A, count: sensorPadding))
            blob.append(buildRootIFD(subIFDOffset: subOffset))
            blob.append(buildSubIFD(jpegOffset: jpegOffset, jpegLength: UInt32(previewJPEG.count)))
        }
        try blob.write(to: url)
    }

    func testHeadDNGWithExifAtEOFSkipsUnusedFieldsAndReadsTailOnlyOnce() throws {
        let jpeg = root.appendingPathComponent("frame.jpg")
        try writeJPEG(jpeg, width: 900, height: 600, number: 8)
        let pixels = try Data(contentsOf: jpeg)
        let tail = 1024 * 1024
        var file = Data(repeating: 0, count: tail + 58)
        func put<T: FixedWidthInteger>(_ n: T, _ offset: Int) {
            withUnsafeBytes(of: n.littleEndian) { file.replaceSubrange(offset..<(offset + $0.count), with: $0) }
        }
        func directory(_ offset: Int, _ fields: [(UInt16, UInt16, UInt32, UInt32)]) {
            put(UInt16(fields.count), offset)
            for (i, field) in fields.enumerated() {
                let p = offset + 2 + i * 12
                put(field.0, p); put(field.1, p+2); put(field.2, p+4); put(field.3, p+8)
            }
        }
        put(UInt32(0x002a4949), 0); put(UInt32(8), 4)
        directory(8, [(0x0100,4,1,6000), (0x0101,4,1,4000), (0x0112,3,1,8),
                      (0x0131,2,15,700_000), (0x0201,4,1,4096), (0x0202,4,1,UInt32(pixels.count)),
                      (0x8769,4,1,UInt32(tail)), (0xC777,4,12,800_000)])
        directory(tail, [(0x9003,2,20,UInt32(tail+30)), (0xA434,2,8,UInt32(tail+50))])
        file.replaceSubrange((tail+30)..., with: "2026:07:19 17:30:00\0Lens 35\0".utf8)
        file.replaceSubrange(4096..<(4096+pixels.count), with: pixels)
        let url = root.appendingPathComponent("tail-exif.dng")
        try file.write(to: url)
        let budget = 512 * 1024 + 58
        let result = try XCTUnwrap(ThumbnailDecoder.decodeQuickly(
            url: url, maxPixelSize: 512, network: true, maximumRawBytes: budget))
        XCTAssertEqual(result.bytesRead, budget)
        XCTAssertEqual(result.metadata?.captureTimestamp, "2026-07-19 17:30:00")
        XCTAssertEqual(result.metadata?.lens, "Lens 35")
        XCTAssertEqual(result.sourceDimensions?.width, 4000)
        XCTAssertEqual(result.sourceDimensions?.height, 6000)
        XCTAssertGreaterThan(result.image.height, result.image.width)
    }

    func testOrientedRawPreviewExtractionChunkCancellationAndDualFormatCollageSample() throws {
        // 1. 验证头部 IFD0 与尾部 IFD0 两种 RAW 布局都能只读几百 KiB 提取旋转后的竖构图预览。
        let previewURL = root.appendingPathComponent("raw-embedded-preview.jpg")
        try writeJPEG(previewURL, width: 900, height: 600, number: 8)
        let previewData = try Data(contentsOf: previewURL)

        for (name, tail) in [("head-ifd.dng", false), ("tail-ifd.dng", true)] {
            let dng = root.appendingPathComponent(name)
            try writeSyntheticOrientedDNG(to: dng, previewJPEG: previewData, orientation: 8, tailIFD: tail)
            let fileSize = (try fm.attributesOfItem(atPath: dng.path)[.size] as? NSNumber)?.intValue ?? 0
            XCTAssertGreaterThan(fileSize, 3 * 1024 * 1024)

            let decoded = try ThumbnailDecoder.decode(url: dng, maxPixelSize: 512)
            let remote = try ThumbnailDecoder.decode(url: dng, maxPixelSize: 512,
                readBudget: ThumbnailDecoder.networkReadBudget, network: true)
            let quick = try XCTUnwrap(ThumbnailDecoder.decodeQuickly(url: dng, maxPixelSize: 512,
                readBudget: ThumbnailDecoder.networkReadBudget, network: true))
            XCTAssertEqual(remote.bytesRead, decoded.bytesRead)
            XCTAssertEqual(quick.bytesRead, decoded.bytesRead)
            XCTAssertEqual(fingerprint(remote.image), fingerprint(decoded.image))
            XCTAssertEqual(fingerprint(quick.image), fingerprint(decoded.image))
            XCTAssertLessThan(decoded.bytesRead, 700 * 1024,
                              "\(name) 应只读取头部与 IFD 窗口，不得读完 3 MiB+ 传感器区（实读 \(decoded.bytesRead) 字节）")
            XCTAssertGreaterThan(decoded.image.height, decoded.image.width,
                                 "\(name) 容器方向为 8，提取的内嵌横图必须旋转为竖图")
            XCTAssertEqual(decoded.sourceDimensions?.width, 4000)
            XCTAssertEqual(decoded.sourceDimensions?.height, 6000)
        }

        // 2. 验证 256 KiB 分块读取在收到取消信号时立即中断并抛出 CancellationError。
        let bigJPG = root.appendingPathComponent("chunk-cancel.jpg")
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 2400, height: 1800, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        var rng: UInt64 = 0x123456789ABCDEF
        for y in stride(from: 0, to: 1800, by: 8) {
            for x in stride(from: 0, to: 2400, by: 8) {
                rng = rng &* 6364136223846793005 &+ 1
                let c = CGFloat((rng >> 33) % 256) / 255
                ctx.setFillColor(CGColor(red: c, green: 1 - c, blue: c * 0.5, alpha: 1))
                ctx.fill(CGRect(x: x, y: y, width: 8, height: 8))
            }
        }
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(bigJPG as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try XCTUnwrap(ctx.makeImage()),
                                   [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        let bigSize = (try fm.attributesOfItem(atPath: bigJPG.path)[.size] as? NSNumber)?.intValue ?? 0
        XCTAssertGreaterThan(bigSize, 600 * 1024)

        var checks = 0
        XCTAssertThrowsError(
            try ThumbnailDecoder.decode(url: bigJPG, maxPixelSize: 1024, readBudget: 64 * 1024) {
                checks += 1
                return checks <= 2
            }
        ) { error in
            XCTAssertTrue(error is CancellationError, "中途取消必须抛出 CancellationError，实际为 \(error)")
        }

        // 3. 验证 RAW+JPG 双格式目录做文件夹拼贴采样时优先选用轻量 JPG，不解码重型 RAW。
        let dualFolder = root.appendingPathComponent("DualFormatShoot", isDirectory: true)
        try fm.createDirectory(at: dualFolder, withIntermediateDirectories: true)
        for idx in 1...6 {
            let name = String(format: "DSC0%04d", idx)
            try Data(repeating: 0x42, count: 1024).write(to: dualFolder.appendingPathComponent("\(name).DNG"))
            try writeJPEG(dualFolder.appendingPathComponent("\(name).JPG"), width: 320, height: 240, number: idx)
        }
        let candidates = try FolderPreviewProvider.pictures(in: dualFolder)
        XCTAssertGreaterThanOrEqual(candidates.count, 4)
        XCTAssertTrue(candidates.allSatisfy { $0.kind == .image },
                      "双格式目录满 4 张 JPG 时拼贴候选应全部优先选 JPG：\(candidates.map(\.name))")

        // 4. 验证流式枚举在网络卷模式下单遍完成、跳过点文件，并在取消时立刻抛出 CancellationError。
        let netSim = try MediaEnumerator.scanStreaming(dualFolder, volume: .network)
        XCTAssertEqual(netSim.count, 12)
        XCTAssertThrowsError(
            try MediaEnumerator.scanStreaming(dualFolder, volume: .network, shouldContinue: { false })
        ) { error in
            XCTAssertTrue(error is CancellationError)
        }
    }

    /// 构造符合 ISO-BMFF (`ftypcrx `) 规范的合成佳能 `.CR3` 文件，支持标准前置 PRVW、mdat 后置 PRVW、
    /// 纯 Track 1 (`CRAW` + `JPEG`) 兜底轨道，以及缺失 `CMT1` IFD0 的伪造容器。
    private func writeSyntheticCanonCR3(to url: URL,
                                        previewJPEG: Data,
                                        thumbJPEG: Data?,
                                        orientation: UInt16,
                                        includeValidCMT1: Bool = true,
                                        includePRVW: Bool = true,
                                        previewAfterMdat: Bool = false,
                                        includeJpgTrackInMdat: Bool = false) throws {
        func be16(_ v: UInt16) -> Data {
            var be = v.bigEndian
            return Data(bytes: &be, count: 2)
        }
        func be32(_ v: UInt32) -> Data {
            var be = v.bigEndian
            return Data(bytes: &be, count: 4)
        }
        func be64(_ v: UInt64) -> Data {
            var be = v.bigEndian
            return Data(bytes: &be, count: 8)
        }
        func le16(_ v: UInt16) -> Data {
            var le = v.littleEndian
            return Data(bytes: &le, count: 2)
        }
        func le32(_ v: UInt32) -> Data {
            var le = v.littleEndian
            return Data(bytes: &le, count: 4)
        }
        func box(_ type: String, _ payload: Data) -> Data {
            precondition(type.utf8.count == 4)
            var out = Data()
            out.append(be32(UInt32(8 + payload.count)))
            out.append(Data(type.utf8))
            out.append(payload)
            return out
        }
        func uuidBox(_ uuid: [UInt8], _ payload: Data) -> Data {
            precondition(uuid.count == 16)
            var out = Data()
            out.append(be32(UInt32(24 + payload.count)))
            out.append(Data("uuid".utf8))
            out.append(contentsOf: uuid)
            out.append(payload)
            return out
        }
        func tiffEntry(tag: UInt16, type: UInt16, count: UInt32, value: Data) -> Data {
            precondition(value.count == 4)
            var d = Data()
            d.append(le16(tag)); d.append(le16(type)); d.append(le32(count)); d.append(value)
            return d
        }

        // 1. `ftyp` (`crx `)
        var ftypPayload = Data("crx ".utf8)
        ftypPayload.append(be32(1))
        ftypPayload.append(Data("crx isom".utf8))
        let ftyp = box("ftyp", ftypPayload)

        // 2. `CMT1` (IFD0) & `CMT2` (ExifIFD) inside `moov -> uuid(85c0b687-820f-11e0-8111-f4ce462b6a48)`
        var canonMoovChildren = box("CNCV", Data("CanonCR3_001".utf8))
        if includeValidCMT1 {
            var cmt1 = Data([0x49, 0x49, 0x2A, 0x00]) + le32(8)
            cmt1.append(le16(4))
            cmt1.append(tiffEntry(tag: 0x0100, type: 4, count: 1, value: le32(6000)))
            cmt1.append(tiffEntry(tag: 0x0101, type: 4, count: 1, value: le32(4000)))
            cmt1.append(tiffEntry(tag: 0x010F, type: 2, count: 4, value: Data("CN\0\0".utf8)))
            cmt1.append(tiffEntry(tag: 0x0112, type: 3, count: 1, value: le16(orientation) + le16(0)))
            cmt1.append(le32(0))
            canonMoovChildren.append(box("CMT1", cmt1))

            var cmt2 = Data([0x49, 0x49, 0x2A, 0x00]) + le32(8)
            cmt2.append(le16(2))
            cmt2.append(tiffEntry(tag: 0xA002, type: 4, count: 1, value: le32(6000)))
            cmt2.append(tiffEntry(tag: 0xA003, type: 4, count: 1, value: le32(4000)))
            cmt2.append(le32(0))
            canonMoovChildren.append(box("CMT2", cmt2))
        }
        if let thumbJPEG {
            // `S_THMB` (`>LHHLHH`, 16 bytes): u32(0), width(u16), height(u16), jpegSize(u32), u16(0), u16(0)
            var thmbPayload = be32(0) + be16(160) + be16(120) + be32(UInt32(thumbJPEG.count)) + be16(0) + be16(0)
            thmbPayload.append(thumbJPEG)
            canonMoovChildren.append(box("THMB", thmbPayload))
        }
        let canonMoovUUID: [UInt8] = [
            0x85, 0xC0, 0xB6, 0x87, 0x82, 0x0F, 0x11, 0xE0,
            0x81, 0x11, 0xF4, 0xCE, 0x46, 0x2B, 0x6A, 0x48
        ]

        // Optional `uuid(eaf42b5e-1c98-4b88-b9fb-b7dc406e4d16)` carrying `PRVW`
        let previewUUIDBytes: [UInt8] = [
            0xEA, 0xF4, 0x2B, 0x5E, 0x1C, 0x98, 0x4B, 0x88,
            0xB9, 0xFB, 0xB7, 0xDC, 0x40, 0x6E, 0x4D, 0x16
        ]
        var previewUUID = Data()
        if includePRVW {
            // `S_PRVW` (`>LHHHHL`, 16 bytes): u32(0), u16(1), width(u16), height(u16), u16(1), jpegSize(u32)
            var prvwPayload = be32(0) + be16(1) + be16(900) + be16(600) + be16(1) + be32(UInt32(previewJPEG.count))
            prvwPayload.append(previewJPEG)
            let prvwBox = box("PRVW", prvwPayload)
            let uuidBody = be32(0) + be32(1) + prvwBox
            previewUUID = uuidBox(previewUUIDBytes, uuidBody)
        }

        // Build `trak` #1 (`CRAW` + `JPEG` child atom, `stsz`, `co64`) when testing Track 1 `JpgFromRaw`.
        func buildMoov(jpgChunkOffset: UInt64) -> Data {
            var moovChildren = uuidBox(canonMoovUUID, canonMoovChildren)
            if includeJpgTrackInMdat {
                // 86-byte VisualSampleEntry header (`CRAW`) + `JPEG` child box (12 bytes).
                var crawPayload = Data(repeating: 0, count: 78) // 8 (box hdr) + 78 = 86 bytes
                crawPayload.replaceSubrange(24..<26, with: be16(6000)) // offset 32..34 in entry
                crawPayload.replaceSubrange(26..<28, with: be16(4000)) // offset 34..36 in entry
                crawPayload.append(box("JPEG", be32(0)))
                let crawEntry = box("CRAW", crawPayload)
                let stsd = box("stsd", be32(0) + be32(1) + crawEntry)
                let stsz = box("stsz", be32(0) + be32(0) + be32(1) + be32(UInt32(previewJPEG.count)))
                let co64 = box("co64", be32(0) + be32(1) + be64(jpgChunkOffset))
                let stbl = box("stbl", stsd + stsz + co64)
                let minf = box("minf", stbl)
                let mdia = box("mdia", minf)
                let trak = box("trak", mdia)
                moovChildren.append(trak)
            }
            return box("moov", moovChildren)
        }

        // Compute deterministic `mdat` payload start so `co64` points to the exact JPEG byte offset.
        let dummyMoov = buildMoov(jpgChunkOffset: 0)
        let beforeMdatCount = ftyp.count + dummyMoov.count + (previewAfterMdat ? 0 : previewUUID.count)
        let mdatPayloadOffset = UInt64(beforeMdatCount + 8)
        let moov = buildMoov(jpgChunkOffset: mdatPayloadOffset)

        let sensorPadding = Data(repeating: 0x5A, count: 3_500_000)
        var mdatPayload = Data()
        if includeJpgTrackInMdat {
            mdatPayload.append(previewJPEG)
        }
        mdatPayload.append(sensorPadding)
        let mdat = box("mdat", mdatPayload)

        var file = Data()
        file.append(ftyp)
        file.append(moov)
        if !previewAfterMdat, !previewUUID.isEmpty {
            file.append(previewUUID)
        }
        file.append(mdat)
        if previewAfterMdat, !previewUUID.isEmpty {
            file.append(previewUUID)
        }
        try file.write(to: url)
    }

    func testCanonCR3PreviewExtractionSkipsMdatAndVerifiesContainerOrientation() throws {
        // 构造象限分明的 900×600 横图预览 + 160×120 小缩略图，并用标准旋转参考图校验方向与像素象限。
        let previewURL = root.appendingPathComponent("cr3-prvw-source.jpg")
        try writeJPEG(previewURL, width: 900, height: 600, number: 3)
        let previewBytes = try Data(contentsOf: previewURL)

        let thumbURL = root.appendingPathComponent("cr3-thmb-source.jpg")
        try writeJPEG(thumbURL, width: 160, height: 120)
        let thumbBytes = try Data(contentsOf: thumbURL)

        // 生成同样四象限配色的参考旋转图像，用来确认方向 8 (逆时针 90°) 与方向 6 (顺时针 90°) 没有转反。
        func orientedReference(orientation: Int) throws -> CGImage {
            let refURL = root.appendingPathComponent("cr3-ref-\(orientation).jpg")
            let src = try XCTUnwrap(CGImageSourceCreateWithData(previewBytes as CFData, nil))
            let rawImg = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
            let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(
                refURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(dest, rawImg, [
                kCGImagePropertyOrientation: orientation,
                kCGImageDestinationLossyCompressionQuality: 0.98
            ] as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(dest))
            return try PreviewDecoder.decode(url: refURL, maxPixelSize: 256).image
        }

        let ref8 = try orientedReference(orientation: 8)
        let ref6 = try orientedReference(orientation: 6)

        // 1. 标准 CR3（PRVW 在 mdat 之前）与后置 PRVW（跳过 3.5 MB mdat 定位尾部 uuid）：
        for (name, afterMdat) in [("canon-standard.cr3", false), ("canon-trailing-prvw.cr3", true)] {
            let cr3 = root.appendingPathComponent(name)
            try writeSyntheticCanonCR3(
                to: cr3, previewJPEG: previewBytes, thumbJPEG: thumbBytes,
                orientation: 8, includeValidCMT1: true, includePRVW: true,
                previewAfterMdat: afterMdat, includeJpgTrackInMdat: false
            )
            let size = (try fm.attributesOfItem(atPath: cr3.path)[.size] as? NSNumber)?.intValue ?? 0
            XCTAssertGreaterThan(size, 3_500_000)

            // 若本机装有 exiftool，独立验证合成的 CR3 容器能被 exiftool 按真实 Canon CR3 识别。
            if !afterMdat, ExifTool.isAvailable {
                let meta = try ExifTool.extract(url: cr3)
                XCTAssertTrue(meta.tags.contains { $0.name == "Orientation" },
                              "exiftool 应能从合成 CR3 的 CMT1 IFD0 读出 Orientation 标签")
            }

            let decoded = try ThumbnailDecoder.decode(url: cr3, maxPixelSize: 256)
            XCTAssertLessThan(decoded.bytesRead, 750 * 1024,
                              "\(name) 必须跳过 3.5 MB mdat 传感器区（实读 \(decoded.bytesRead) 字节）")
            XCTAssertGreaterThan(decoded.image.height, decoded.image.width,
                                 "\(name) CMT1 Orientation=8 必须旋转为竖图")
            XCTAssertGreaterThanOrEqual(max(decoded.image.width, decoded.image.height), 240,
                                        "\(name) 必须跳过 160×120 THMB、采用清晰 PRVW 预览")
            XCTAssertEqual(decoded.sourceDimensions?.width, 4000)
            XCTAssertEqual(decoded.sourceDimensions?.height, 6000)

            let diff = zip(fingerprint(ref8), fingerprint(decoded.image))
                .map { abs(Int($0) - Int($1)) }.reduce(0, +) / 256
            XCTAssertLessThan(diff, 14, "\(name) 旋转方向必须与 EXIF Orientation=8 像素一致（diff=\(diff)）")

            let quick = try XCTUnwrap(try ThumbnailDecoder.decodeQuickly(url: cr3, maxPixelSize: 256))
            XCTAssertLessThan(quick.bytesRead, 750 * 1024)
            XCTAssertGreaterThan(quick.image.height, quick.image.width)
        }

        // 2. 无 PRVW 时，回退提取 moov -> trak #1 (`CRAW` + `JPEG` + `co64`) 在 mdat 头部的 JpgFromRaw 切片：
        let trackOnlyCR3 = root.appendingPathComponent("canon-track1-fallback.cr3")
        try writeSyntheticCanonCR3(
            to: trackOnlyCR3, previewJPEG: previewBytes, thumbJPEG: thumbBytes,
            orientation: 6, includeValidCMT1: true, includePRVW: false,
            previewAfterMdat: false, includeJpgTrackInMdat: true
        )
        let trackDecoded = try ThumbnailDecoder.decode(url: trackOnlyCR3, maxPixelSize: 256)
        XCTAssertLessThan(trackDecoded.bytesRead, 750 * 1024,
                          "Track 1 JpgFromRaw 兜底也只应按 stsz 定点读取 JPEG 切片，不读后续 3.5 MB CRX 数据")
        XCTAssertGreaterThan(trackDecoded.image.height, trackDecoded.image.width)
        XCTAssertEqual(trackDecoded.sourceDimensions?.width, 4000)
        XCTAssertEqual(trackDecoded.sourceDimensions?.height, 6000)
        let diff6 = zip(fingerprint(ref6), fingerprint(trackDecoded.image))
            .map { abs(Int($0) - Int($1)) }.reduce(0, +) / 256
        XCTAssertLessThan(diff6, 14, "Track 1 兜底旋转必须与 Orientation=6 像素一致（diff=\(diff6)）")

        // 3. 缺失有效 CMT1 IFD0 的伪造/损坏 CR3 绝不发布方向未经校验的内嵌像素：
        let malformedCR3 = root.appendingPathComponent("canon-malformed.cr3")
        try writeSyntheticCanonCR3(
            to: malformedCR3, previewJPEG: previewBytes, thumbJPEG: nil,
            orientation: 8, includeValidCMT1: false, includePRVW: true,
            previewAfterMdat: false, includeJpgTrackInMdat: false
        )
        XCTAssertNil(try ThumbnailDecoder.decodeQuickly(url: malformedCR3, maxPixelSize: 256),
                     "缺失 CMT1 IFD0 校验的 CR3 不得通过快速通道发布方向不明的预览")
        XCTAssertThrowsError(try ThumbnailDecoder.decode(url: malformedCR3, maxPixelSize: 256),
                             "缺失有效传感器与 CMT1 结构的伪造 CR3 必须报错而非静默输出错误方向画面")
    }

    @MainActor
    func testFileInfoWindowSummarizesSelectionAndUpdatesDefaultOpenWithWithoutCustomShortcuts() throws {
        let browser = BrowserController()
        browser.session.load(library)
        XCTAssertTrue(spin { !browser.session.isLoading && browser.session.items.count >= 4 })

        // 1. 菜单项校验：不绑定自创快捷键（如 ⌘I）。
        let menus = AppMenus.make(browser: browser)
        let fileMenu = try XCTUnwrap(menus.items.first { $0.submenu?.title == "文件" }?.submenu)
        let infoMenuItem = try XCTUnwrap(fileMenu.items.first { $0.action == #selector(BrowserController.showFileInfo) })
        XCTAssertEqual(infoMenuItem.title, "显示简介")
        XCTAssertEqual(infoMenuItem.keyEquivalent, "", "遵循项目规范：显示简介不得添加应用自创快捷键")
        XCTAssertTrue(browser.validateMenuItem(infoMenuItem))

        let infoController = FileInfoWindowController.shared
        let originalSetter = infoController.defaultAppSetter
        defer {
            infoController.defaultAppSetter = originalSetter
            infoController.closeForTesting()
        }

        // 2. 单文件简介：展示精确大小、位置与默认打开方式列表。
        let firstPhoto = try XCTUnwrap(browser.session.items.first { !$0.isDirectory })
        browser.session.select(firstPhoto.url)
        browser.showFileInfo()
        XCTAssertTrue(infoController.isVisibleForTesting)
        XCTAssertEqual(infoController.windowTitleForTesting, "\(firstPhoto.name) 简介")
        XCTAssertFalse(infoController.openWithSectionHiddenForTesting)
        XCTAssertNotNil(infoController.targetUTTypeForTesting)
        let fields = Dictionary(uniqueKeysWithValues: infoController.summaryFieldsForTesting)
        XCTAssertTrue(fields["大小"]?.contains("字节") == true)
        XCTAssertEqual(fields["位置"], firstPhoto.url.deletingLastPathComponent().path)

        // 3. 选入一个不同的应用后「全部更改…」才激活，确认后走注入的关联写入器并刷新「（默认）」标识（不污染用户真实系统设置）。
        let fakeApp = URL(fileURLWithPath: "/System/Applications/Preview.app")
        let alternateApp = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        let candidateToPick = infoController.openWithAppURLsForTesting.first?.standardizedFileURL == fakeApp.standardizedFileURL
            ? alternateApp : fakeApp
        infoController.selectOrInsertCustomApplication(candidateToPick)
        XCTAssertTrue(infoController.canChangeAllDefaultAppForTesting, "切换到非当前默认应用后应允许点击「全部更改…」")

        var capturedPair: (URL, String)?
        infoController.defaultAppSetter = { appURL, utType, completion in
            capturedPair = (appURL, utType.identifier)
            completion(nil)
        }
        let utType = try XCTUnwrap(infoController.targetUTTypeForTesting)
        let cancelSheet = try XCTUnwrap(infoController.requestDefaultChangeForTesting())
        let parent = try XCTUnwrap(cancelSheet.sheetParent)
        XCTAssertEqual(cancelSheet.defaultButtonCell?.title, L("取消"))
        parent.endSheet(cancelSheet, returnCode: .alertFirstButtonReturn)
        XCTAssertTrue(spin { parent.attachedSheet == nil })
        XCTAssertNil(capturedPair)
        let confirmSheet = try XCTUnwrap(infoController.requestDefaultChangeForTesting())
        parent.endSheet(confirmSheet, returnCode: .alertSecondButtonReturn)
        XCTAssertTrue(spin { capturedPair != nil && !infoController.feedbackTextForTesting.isEmpty })
        XCTAssertEqual(capturedPair?.0.standardizedFileURL, candidateToPick.standardizedFileURL)
        XCTAssertEqual(capturedPair?.1, utType.identifier)
        XCTAssertFalse(infoController.canChangeAllDefaultAppForTesting, "应用新默认关联后按钮应恢复置灰")
        XCTAssertTrue(infoController.openWithTitlesForTesting.first?.contains("（默认）") == true)
        XCTAssertTrue(infoController.feedbackTextForTesting.contains("默认"))

        // 4. 混选文件夹时，在后台计算所有子目录，隐藏打开方式。
        browser.session.setSelection(IndexSet([0, 1, 2]))
        browser.showFileInfo()
        XCTAssertEqual(infoController.windowTitleForTesting, "3 个项目 简介")
        XCTAssertTrue(spin { !infoController.measuringForTesting })
        let multiFields = Dictionary(uniqueKeysWithValues: infoController.summaryFieldsForTesting)
        XCTAssertTrue(multiFields["总大小"]?.contains("字节") == true)
        XCTAssertTrue(infoController.openWithSectionHiddenForTesting)

        // 5. 当前文件夹简介：初始状态不能把直属项目大小展示为总大小。
        browser.showCurrentFolderInfo()
        XCTAssertTrue(infoController.openWithSectionHiddenForTesting)
        XCTAssertTrue(infoController.measuringForTesting)
        XCTAssertTrue(spin { !infoController.measuringForTesting })
        let folderFields = Dictionary(uniqueKeysWithValues: infoController.summaryFieldsForTesting)
        XCTAssertEqual(folderFields["种类"], "文件夹")
        XCTAssertEqual(folderFields["包含"], "14 个文件、1 个文件夹")
        XCTAssertTrue(folderFields["大小"]?.contains("字节") == true)
    }

    @MainActor
    func testNightRawPreviewFolderSampleCacheUnifiedGlassAndUserPreferences() throws {
        // 1. 夜景/深色背景 RAW（内嵌完整 FF D9 JPEG 中 >80% 像素为深黑夜空）不得被误判为截断黑帧而回退整文件解码。
        let nightCtx = try XCTUnwrap(CGContext(
            data: nil, width: 960, height: 640, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        nightCtx.setFillColor(NSColor(calibratedRed: 0.01, green: 0.01, blue: 0.015, alpha: 1).cgColor)
        nightCtx.fill(CGRect(x: 0, y: 0, width: 960, height: 640))
        nightCtx.setFillColor(NSColor.white.cgColor)
        nightCtx.fill(CGRect(x: 420, y: 280, width: 80, height: 80))
        let nightImage = try XCTUnwrap(nightCtx.makeImage())
        let nightJPEGData = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(nightJPEGData, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, nightImage, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))

        let nightARW = root.appendingPathComponent("NightScene.ARW")
        try writeSyntheticOrientedDNG(to: nightARW, previewJPEG: nightJPEGData as Data, orientation: 1, tailIFD: false)
        let extracted = try XCTUnwrap(ThumbnailDecoder.decodeQuickly(url: nightARW, maxPixelSize: 576))
        XCTAssertEqual(extracted.image.width, 576)
        XCTAssertLessThan(extracted.bytesRead, 900 * 1024, "完整夜景 RAW 预览必须走头部快取，不得下载数 MB 传感器区")

        // 2. 子目录轻量样本快照：子目录 mtime 不变时 0 次实时枚举直出候选，mtime 变化后立即失效。
        let idxCache = DirectoryIndexCache(root: root.appendingPathComponent("SampleIdxCache"), persistsToDisk: true)
        let subFolder = root.appendingPathComponent("2026-10-03", isDirectory: true)
        try fm.createDirectory(at: subFolder, withIntermediateDirectories: true)
        let sampleItem = MediaItem(url: subFolder.appendingPathComponent("p1.jpg"), name: "p1.jpg",
                                   kind: .image, isDirectory: false, size: 1024,
                                   modified: Date(timeIntervalSince1970: 1000),
                                   created: Date(timeIntervalSince1970: 1000), fileID: 0)
        idxCache.storeFolderSample([sampleItem], for: subFolder, directoryModified: 2000.0)
        XCTAssertEqual(idxCache.cachedFolderSample(for: subFolder, directoryModified: 2000.0)?.count, 1)
        XCTAssertNil(idxCache.cachedFolderSample(for: subFolder, directoryModified: 2005.0),
                     "父目录枚举发现子目录修改时间更新时必须作废旧拼贴样本")

        // 3. 导航和信息栏改用系统工具栏按钮，不再给图标套一层玻璃。排列比例保留单选滑块。
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        browser.showWindow(nil)
        window.setFrame(NSRect(x: 0, y: 0, width: 1360, height: 860), display: false)
        defer { window.orderOut(nil) }
        window.layoutIfNeeded()
        let toolbar = try XCTUnwrap(browser.toolbarForTesting)
        for id: NSToolbarItem.Identifier in [.navigationBack, .navigationForward, .photoInfo] {
            let item = try XCTUnwrap(toolbar.items.first { $0.itemIdentifier == id })
            XCTAssertNotNil(item.image)
            XCTAssertTrue(item.target === browser)
            XCTAssertEqual(item.isNavigational, id != .photoInfo)
            XCTAssertNil(item.view, "使用系统按钮，避免任何额外的玻璃外框")
            let action = id == .photoInfo ? #selector(BrowserController.toggleInspector)
                : (id == .navigationBack ? #selector(BrowserController.goBack) : #selector(BrowserController.goForward))
            XCTAssertEqual(item.action, action)
        }
        let searchItem = try XCTUnwrap(toolbar.items.first { $0.itemIdentifier == .photoSearch } as? GlassSearchToolbarItem)
        if #available(macOS 27.0, *) {
            XCTAssertTrue((searchItem.glass as? NSGlassEffectView)?.effectIsInteractive == true)
        } else if #available(macOS 26.0, *) {
            XCTAssertTrue(searchItem.glass is NSGlassEffectView)
        } else {
            XCTAssertTrue(searchItem.glass is NSVisualEffectView)
        }
        let styleItem = try XCTUnwrap(toolbar.items.first { $0.itemIdentifier == .gridStyle } as? GlassToolbarItem)
        if #available(macOS 27.0, *) { XCTAssertEqual(styleItem.control.role, .tabs) }
        XCTAssertEqual(styleItem.control.trackingMode, .selectOne)

        // 4. 设置偏好：外观主题（跟随系统/浅色/深色）与关闭窗口行为持久化往返，以及实时切换日/夜间模式时侧栏与底栏背景色同步刷新。
        let origAppearance = BrowserStorage.defaults.string(forKey: AppPreferences.appearanceModeKey)
        let origClose = BrowserStorage.defaults.string(forKey: AppPreferences.closeBehaviorKey)
        defer {
            if let origAppearance { BrowserStorage.defaults.set(origAppearance, forKey: AppPreferences.appearanceModeKey) }
            else { BrowserStorage.defaults.removeObject(forKey: AppPreferences.appearanceModeKey) }
            AppPreferences.applyAppearance()
            if let origClose { BrowserStorage.defaults.set(origClose, forKey: AppPreferences.closeBehaviorKey) }
            else { BrowserStorage.defaults.removeObject(forKey: AppPreferences.closeBehaviorKey) }
        }
        func layerBrightness(_ cgColor: CGColor?) throws -> CGFloat {
            let color = try XCTUnwrap(cgColor.flatMap { NSColor(cgColor: $0)?.usingColorSpace(.sRGB) })
            return color.brightnessComponent
        }
        let settingsModel = CacheSettingsModel(cache: ThumbnailCache(root: root.appendingPathComponent("PrefCache")))
        settingsModel.applyAppearanceMode(.dark)
        XCTAssertEqual(AppPreferences.appearanceMode, .dark)
        window.displayIfNeeded()
        let darkSidebarLuma = try layerBrightness(browser.sidebar.layer?.backgroundColor)
        let darkStatusLuma = try layerBrightness(browser.statusBarForTesting.superview?.layer?.backgroundColor)
        settingsModel.applyAppearanceMode(.light)
        XCTAssertEqual(AppPreferences.appearanceMode, .light)
        window.displayIfNeeded()
        let lightSidebarLuma = try layerBrightness(browser.sidebar.layer?.backgroundColor)
        let lightStatusLuma = try layerBrightness(browser.statusBarForTesting.superview?.layer?.backgroundColor)
        XCTAssertGreaterThan(lightSidebarLuma, darkSidebarLuma + 0.4,
                             "从深色切到浅色模式后，左侧栏背景色必须实时变为浅色（dark=\(darkSidebarLuma), light=\(lightSidebarLuma)）")
        XCTAssertGreaterThan(lightStatusLuma, darkStatusLuma + 0.4,
                             "从深色切到浅色模式后，底部路径栏背景色必须实时变为浅色（dark=\(darkStatusLuma), light=\(lightStatusLuma)）")
        settingsModel.applyAppearanceMode(.system)
        XCTAssertEqual(AppPreferences.appearanceMode, .system)

        settingsModel.applyCloseBehavior(.quitApp)
        XCTAssertEqual(AppPreferences.closeWindowBehavior, .quitApp)
        settingsModel.applyCloseBehavior(.keepRunning)
        XCTAssertEqual(AppPreferences.closeWindowBehavior, .keepRunning)

        // 5. 相机 DCF 4:3 (160×120) 上下纯黑边 + 超长 APP2 挤出 SOF0 后的竖拍方向修正，以及照片墙不闪低清 JPEG 过渡态。
        let thumbCtx = try XCTUnwrap(CGContext(
            data: nil, width: 160, height: 120, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        thumbCtx.setFillColor(NSColor.black.cgColor)
        thumbCtx.fill(CGRect(x: 0, y: 0, width: 160, height: 120))
        thumbCtx.setFillColor(NSColor(calibratedRed: 0.25, green: 0.55, blue: 0.85, alpha: 1).cgColor)
        thumbCtx.fill(CGRect(x: 0, y: 8, width: 160, height: 104))
        let thumbJPEG = NSMutableData()
        let thumbDest = try XCTUnwrap(CGImageDestinationCreateWithData(thumbJPEG, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(thumbDest, try XCTUnwrap(thumbCtx.makeImage()),
                                   [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(thumbDest))

        let syntheticCameraJPG = try buildCameraJPEGWithLetterboxExifAndLargeAPP2(
            at: root.appendingPathComponent("RicohPortrait.JPG"),
            embeddedThumb: thumbJPEG as Data,
            orientation: 8
        )
        let fixedQuick = try XCTUnwrap(ThumbnailDecoder.decodeQuickly(
            url: syntheticCameraJPG, maxPixelSize: 256, readBudget: 64 * 1024, minimumEdge: 96
        ))
        XCTAssertLessThan(fixedQuick.image.width, fixedQuick.image.height,
                          "SOF0 被大段 APP2 挤出 64KB 窗口时，竖拍 JPEG 内嵌缩略图仍必须按 APP1 IFD0 旋转为竖图")
        XCTAssertLessThanOrEqual(fixedQuick.image.width, 108,
                                 "相机 DCF 160×120 上下各 8px 纯黑边必须被自动裁除（实际宽=\(fixedQuick.image.width)）")
    }

    /// 构造模拟索尼/理光真机的 JPEG：APP1 (IFD0 Orientation + IFD1 160×120 黑边缩略图) + 40KB APP2（把 SOF0 挤到 64KB 之后）。
    private func buildCameraJPEGWithLetterboxExifAndLargeAPP2(at url: URL, embeddedThumb: Data, orientation: UInt16) throws -> URL {
        let baseURL = root.appendingPathComponent("base-body.jpg")
        try writeJPEG(baseURL, width: 600, height: 900, number: 5)
        let baseBytes = try Data(contentsOf: baseURL)

        func le16(_ v: UInt16) -> Data { var x = v.littleEndian; return Data(bytes: &x, count: 2) }
        func le32(_ v: UInt32) -> Data { var x = v.littleEndian; return Data(bytes: &x, count: 4) }
        func be16(_ v: UInt16) -> Data { var x = v.bigEndian; return Data(bytes: &x, count: 2) }

        // TIFF: header(8) + IFD0(2 + 2*12 + 4 = 30 -> offset 8..38) + IFD1(2 + 3*12 + 4 = 42 -> offset 38..80) + thumb(offset 80..)
        var tiff = Data([0x49, 0x49, 0x2A, 0x00]) + le32(8)
        // IFD0: Make(0x010F), Orientation(0x0112), nextIFD = 38
        tiff.append(le16(2))
        tiff.append(le16(0x010F) + le16(2) + le32(4) + Data("RIC\0".utf8))
        tiff.append(le16(0x0112) + le16(3) + le32(1) + le16(orientation) + le16(0))
        tiff.append(le32(38))
        // IFD1: Compression=6(0x0103), JPEGInterchangeFormat=80(0x0201), Length(0x0202)
        tiff.append(le16(3))
        tiff.append(le16(0x0103) + le16(3) + le32(1) + le16(6) + le16(0))
        tiff.append(le16(0x0201) + le16(4) + le32(1) + le32(80))
        tiff.append(le16(0x0202) + le16(4) + le32(1) + le32(UInt32(embeddedThumb.count)))
        tiff.append(le32(0))
        tiff.append(embeddedThumb)

        let app1Payload = Data("Exif\0\0".utf8) + tiff
        let app2Payload = Data("MPF\0".utf8) + Data(repeating: 0x33, count: 60 * 1024)

        var out = Data([0xFF, 0xD8])
        out.append(Data([0xFF, 0xE1]) + be16(UInt16(app1Payload.count + 2)) + app1Payload)
        out.append(Data([0xFF, 0xE2]) + be16(UInt16(app2Payload.count + 2)) + app2Payload)
        // Append everything from baseBytes after SOI (0xFF 0xD8)
        out.append(baseBytes.dropFirst(2))
        try out.write(to: url)
        return url
    }

}

extension RefinementTests {
    @MainActor
    func testApproximateSeekAlwaysFinishesExactlyWhenTheThumbStopsOrLifts() throws {
        for lift in [true, false] {
            var precise = [Bool]()
            var targets = [Double]()
            var callbacks = [(Bool) -> Void]()
            var result: Bool?
            func record(exact: Bool) -> VideoScrubber.Seek {
                { time, callback in
                    precise.append(exact)
                    targets.append(time.seconds)
                    callbacks.append(callback)
                }
            }
            let scrub = VideoScrubber(origin: 0, rate: 1, network: true, availability: { _ in .ready },
                seek: record(exact: true), previewSeek: record(exact: false), interrupt: { XCTFail("unexpected interrupt") })
            scrub.onFinish = { result = $0 }
            scrub.move(to: 20)
            XCTAssertEqual(precise, [false])
            if lift { scrub.finish(at: 20) }
            callbacks[0](true)
            guard spin(seconds: 1, until: { callbacks.count == 2 }) else { return XCTFail("少了精确定位") }
            XCTAssertEqual(precise, [false, true])
            XCTAssertEqual(targets, [20, 20])
            XCTAssertNil(result)
            callbacks[1](true)
            if !lift { scrub.finish(at: 20) }
            XCTAssertEqual(result, true)
            XCTAssertEqual(callbacks.count, 2)
        }
    }

    @MainActor
    func testOneFailedPreviewCanRecoverWithoutLiftingAndOnlySeeksLatestPosition() {
        var targets = [Double]()
        var callbacks = [(Bool) -> Void]()
        let scrub = VideoScrubber(origin: 1, rate: 0, network: true, availability: { _ in .ready },
            seek: { time, callback in targets.append(time.seconds); callbacks.append(callback) },
            interrupt: {})
        scrub.move(to: 2)
        callbacks[0](false)
        for i in 3...50 { scrub.move(to: Double(i)) }
        XCTAssertEqual(targets, [2])
        guard spin(seconds: 1, until: { callbacks.count == 2 }) else { return XCTFail("缓冲后没有重试最新位置") }
        XCTAssertEqual(targets, [2, 50])
        callbacks[1](true)
        XCTAssertFalse(scrub.isWaiting)
        scrub.finish(at: 50)
        XCTAssertEqual(targets.count, 2)
    }

    @MainActor
    func testSlowSeekSkipsObsoleteTargetsAndNeverQueuesBehindTheThumb() throws {
        var submitted: [Double] = []
        var callbacks: [(Bool) -> Void] = []
        var interrupted = 0
        var finished: Bool?
        let scrub = VideoScrubber(origin: 4, rate: 1, network: true, availability: { _ in .ready },
            seek: { target, completion in
                submitted.append(target.seconds)
                callbacks.append(completion)
            }, interrupt: { interrupted += 1 })
        scrub.onFinish = { finished = $0 }
        scrub.move(to: 10)
        for i in 1...300 { scrub.move(to: 10 + Double(i) / 10) }
        scrub.move(to: 21.25)
        XCTAssertTrue(spin(seconds: 0.8) { scrub.isWaiting })
        XCTAssertEqual(scrub.target, 21.25)
        XCTAssertEqual(submitted, [10], "慢盘上只能有一次未完成的定位")
        XCTAssertEqual(interrupted, 0)
        callbacks[0](true)
        XCTAssertEqual(submitted, [10, 21.25], "向反方向回拖后不再经过早先的 40 秒")
        scrub.move(to: 15.5)
        scrub.finish(at: 15.5)
        XCTAssertEqual(submitted.count, 2)
        callbacks[1](true)
        XCTAssertEqual(submitted, [10, 21.25, 15.5])
        XCTAssertNil(finished)
        callbacks[2](true)
        XCTAssertEqual(finished, true)
        XCTAssertFalse(scrub.isWaiting)
        callbacks[0](false)
        scrub.move(to: 77)
        XCTAssertEqual(submitted.count, 3)
        XCTAssertEqual(finished, true)
    }

    @MainActor
    func testBlockedRangeAndFailureCanWaitForDataOrUseOneFinalAttempt() throws {
        var access = VideoScrubber.Availability.preparing
        var times: [Double] = []
        var callbacks: [(Bool) -> Void] = []
        let scrub = VideoScrubber(origin: 3, rate: 0, network: true, availability: { _ in access },
            seek: { target, complete in times.append(target.seconds); callbacks.append(complete) },
            interrupt: { XCTFail("正常缓冲不应反复取消定位") })
        scrub.move(to: 20)
        access = .outsideRange
        scrub.move(to: 25)
        XCTAssertTrue(spin(seconds: 0.9) { scrub.isWaiting })
        XCTAssertTrue(times.isEmpty)
        access = .ready
        XCTAssertTrue(spin(seconds: 0.9) { times == [25] }, "停住时新缓冲区到达也要追上目标")
        callbacks[0](false)
        for i in 26...55 { scrub.move(to: Double(i)) }
        XCTAssertEqual(times, [25])
        var result: Bool?
        scrub.onFinish = { result = $0 }
        scrub.finish(at: 55)
        XCTAssertEqual(times, [25,55])
        callbacks[1](true)
        XCTAssertEqual(result, true)
        XCTAssertFalse(scrub.isWaiting)
    }

    @MainActor
    func testCancelSeekRestoresOriginalTimeAndTeardownIgnoresOldCompletions() throws {
        var submitted: [Double] = []
        var callbacks: [(Bool) -> Void] = []
        var interrupted = 0
        var results: [Bool] = []
        let scrub = VideoScrubber(origin: 12.5, rate: 1, network: false, availability: { _ in .ready },
            seek: { target, complete in submitted.append(target.seconds); callbacks.append(complete) },
            interrupt: { interrupted += 1 })
        scrub.onFinish = { results.append($0) }
        scrub.move(to: 58)
        scrub.move(to: 61)
        scrub.finish(at: 61, cancelling: true)
        XCTAssertEqual(interrupted, 1)
        XCTAssertEqual(submitted, [58, 12.5])
        callbacks[0](true)
        XCTAssertTrue(results.isEmpty)
        scrub.invalidate()
        callbacks[1](true)
        XCTAssertTrue(results.isEmpty)
        XCTAssertEqual(interrupted, 2)
        XCTAssertEqual(submitted.count, 2)
    }

    @MainActor
    func testPlayingMoviePausesDuringDragResumesAfterLiftAndCannotResumeOnAnotherFile() throws {
        let movie = try makeVideo()
        let still = try writeJPEG(root.appendingPathComponent("after.jpg"))
        let b = BrowserController()
        let window = try XCTUnwrap(b.window)
        window.makeKeyAndOrderFront(nil)
        defer { b.stopMediaTasks(); window.orderOut(nil) }
        b.open(root)
        XCTAssertTrue(spin { !b.scanning })
        b.session.select(movie)
        b.openSelection()
        let detail = b.singleControllerForTesting
        XCTAssertTrue(spin { detail.playerForTesting?.currentItem?.status == .readyToPlay &&
            b.detailTransitionForTesting == nil })
        let player = try XCTUnwrap(detail.playerForTesting)
        let slider = detail.playbackControlsForTesting.slider
        let e = SampleGesture()
        e.point = slider.convert(CGPoint(x: slider.bounds.midX, y: slider.bounds.midY), to: nil)
        func slide(_ phase: NSEvent.Phase, _ dx: CGFloat) {
            e.stagePhase = phase
            e.x = slider.bounds.width * dx
            e.time += 0.02
            window.sendEvent(e)
        }
        XCTAssertTrue(player.isMuted)
        XCTAssertTrue(spin { player.currentTime().seconds > 0.12 })
        slide(.began, 0.34)
        slide(.changed, 0.13)
        let target = slider.doubleValue
        XCTAssertGreaterThan(target, 0.95)
        XCTAssertTrue(spin { abs(player.currentTime().seconds - target) < 0.02 })
        XCTAssertEqual(player.rate, 0)
        XCTAssertTrue(detail.isScrubbingTimeline)
        slide(.ended, 0)
        XCTAssertTrue(spin { player.rate > 0 && !detail.videoScrubActiveForTesting })
        slide(.began, -0.29)
        XCTAssertEqual(player.rate, 0)
        b.session.select(still)
        slide(.ended, 0)
        XCTAssertTrue(spin { b.canvas.displayedURL == still })
        XCTAssertNil(detail.playerForTesting)
        XCTAssertFalse(detail.isScrubbingTimeline)
        XCTAssertFalse(detail.videoScrubActiveForTesting)
        XCTAssertEqual(player.rate, 0)
    }
}

extension RefinementTests {
    @MainActor
    func testStuckIntermediateSeekDoesNotBlockLiftOrOverwriteTheFinalTime() {
        var submitted: [Double] = []
        var callbacks: [(Bool) -> Void] = []
        var interrupts = 0
        var results: [Bool] = []
        let scrub = VideoScrubber(origin: 1.5, rate: 0, network: true, availability: { _ in .ready },
            seek: { target, complete in submitted.append(target.seconds); callbacks.append(complete) },
            interrupt: { interrupts += 1 })
        scrub.onFinish = { results.append($0) }
        scrub.move(to: 10)
        scrub.move(to: 11)
        scrub.finish(at: 12)
        XCTAssertEqual(submitted, [10])
        guard spin(seconds: 1, until: { submitted == [10,12] }) else {
            XCTFail("松手后不能永远等中间帧")
            return
        }
        XCTAssertEqual(interrupts, 1)
        callbacks[1](true)
        callbacks[0](false)
        XCTAssertEqual(results, [true])
        XCTAssertEqual(scrub.target, 12)
        XCTAssertFalse(scrub.isWaiting)
    }
}

extension RefinementTests {
    @MainActor
    func testUnsupportedVideoTrackDoesNotPresentAnUnresponsiveTimeline() async throws {
        let url = try makeVideo()
        // A generated movie with a well-formed sample entry but a codec
        // unknown to this player. Do not depend on HEVC support of the host.
        var bytes = try Data(contentsOf: url)
        let entry = Data("avc1".utf8) + Data([0,0,0,0,0,0,0,1])
        let range = try XCTUnwrap(bytes.range(of: entry))
        bytes.replaceSubrange(range.lowerBound..<(range.lowerBound + 4), with: "zzzz".utf8)
        try bytes.write(to: url)
        let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .video)
        let video = try XCTUnwrap(tracks.first)
        let canDecode = try await video.load(.isPlayable)
        XCTAssertFalse(canDecode)
        let b = BrowserController()
        let window = try XCTUnwrap(b.window)
        window.makeKeyAndOrderFront(nil)
        defer { b.stopMediaTasks(); window.orderOut(nil) }
        b.open(root)
        let deadline = Date().addingTimeInterval(4)
        while b.scanning && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        b.session.select(url)
        b.openSelection()
        let detail = b.singleControllerForTesting
        let reason = L("无法解码，请用默认应用打开")
        while detail.visibleNoticeForTesting != reason && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(detail.visibleNoticeForTesting, reason)
        XCTAssertNil(detail.playerForTesting)
        XCTAssertTrue(detail.playbackControlsForTesting.bar.isHidden)
        XCTAssertFalse(detail.videoScrubActiveForTesting)
        XCTAssertEqual(b.session.currentURL, url)
    }
}

extension RefinementTests {
    @MainActor
    func testSoundButtonOnlyAffectsCurrentMovieAndNeverStartsPausedPlayback() async throws {
        let movie = AVURLAsset(url: try makeVideo())
        let audio = AVURLAsset(url: try makeSilentAudio())
        let composition = AVMutableComposition()
        for (asset, type) in [(movie, AVMediaType.video), (audio, .audio)] {
            let tracks = try await asset.loadTracks(withMediaType: type)
            let source = try XCTUnwrap(tracks.first)
            let target = try XCTUnwrap(composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid))
            try target.insertTimeRange(CMTimeRange(start: .zero, duration: CMTime(seconds: 2, preferredTimescale: 600)),
                                       of: source, at: .zero)
        }
        let first = root.appendingPathComponent("A.mov")
        let second = root.appendingPathComponent("B.mov")
        let export = try XCTUnwrap(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough))
        try await export.export(to: first, as: .mov)
        try fm.copyItem(at: first, to: second)
        let browser = BrowserController()
        browser.showWindow(nil)
        defer { browser.stopMediaTasks(); browser.window?.orderOut(nil) }
        let detail = browser.singleControllerForTesting
        let ui = detail.playbackControlsForTesting
        func waitFor(_ condition: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(5)
            while !condition() && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertTrue(condition())
        }
        browser.open(root)
        try await waitFor { !browser.scanning }
        browser.session.select(first)
        browser.openSelection()
        try await waitFor { detail.playerForTesting?.currentTime().seconds ?? 0 > 0.1 }
        let player = try XCTUnwrap(detail.playerForTesting)
        XCTAssertTrue(player.isMuted)
        XCTAssertFalse(ui.mute.isHidden)
        XCTAssertTrue(ui.mute.isEnabled)
        XCTAssertEqual(ui.mute.accessibilityLabel(), L("解除静音"))
        browser.window?.layoutIfNeeded()
        let mutedFrame = ui.mute.convert(ui.mute.bounds, to: ui.bar)
        XCTAssertTrue(ui.bar.bounds.contains(mutedFrame))
        XCTAssertEqual(mutedFrame.width, 40, accuracy: 0.5)
        XCTAssertEqual(mutedFrame.height, 40, accuracy: 0.5)
        XCTAssertTrue(detail.togglePlayback())
        let position = player.currentTime().seconds
        ui.mute.performClick(nil)
        XCTAssertFalse(player.isMuted)
        XCTAssertEqual(ui.mute.accessibilityLabel(), L("静音"))
        browser.window?.layoutIfNeeded()
        XCTAssertEqual(ui.mute.convert(ui.mute.bounds, to: ui.bar), mutedFrame)
        XCTAssertEqual(player.rate, 0)
        XCTAssertEqual(player.currentTime().seconds, position, accuracy: 0.05)
        detail.showSelection()
        XCTAssertTrue(detail.playerForTesting === player)
        XCTAssertFalse(player.isMuted)
        XCTAssertEqual(player.rate, 0)
        ui.mute.performClick(nil)
        XCTAssertTrue(player.isMuted)
        XCTAssertTrue(detail.togglePlayback())
        ui.mute.performClick(nil)
        XCTAssertFalse(player.isMuted)
        XCTAssertGreaterThan(player.rate, 0)
        browser.session.select(second)
        try await waitFor { detail.playerForTesting !== player && (detail.playerForTesting?.currentTime().seconds ?? 0) > 0.1 }
        XCTAssertEqual(player.rate, 0)
        XCTAssertTrue(try XCTUnwrap(detail.playerForTesting).isMuted)
        XCTAssertEqual(ui.mute.toolTip, L("解除静音"))
        XCTAssertGreaterThan(try XCTUnwrap(detail.playerForTesting).rate, 0)
        browser.goBack()
        XCTAssertNil(detail.playerForTesting)
        XCTAssertTrue(ui.mute.isHidden)
    }
}
