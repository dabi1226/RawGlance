import XCTest
import AppKit
@testable import PhotoBrowser
@testable import PhotoBrowserCore

/// No device injection or changes to system preferences. Exercise the same
/// phase/region path as NSWindow while retaining explicit event timestamps.
final class SampleGesture: NSEvent {
    var kind: EventType = .scrollWheel
    var stagePhase: Phase = .began
    var inertia: Phase = []
    var point = NSPoint.zero
    var time: TimeInterval = 1
    var x: CGFloat = 0, y: CGFloat = 0
    var scale: CGFloat = 0
    var precise = true, inverted = false
    var flags: ModifierFlags = []
    override var modifierFlags: ModifierFlags { flags }
    override var type: EventType { kind }
    override var locationInWindow: NSPoint { point }
    override var phase: Phase { stagePhase }
    override var momentumPhase: Phase { inertia }
    override var scrollingDeltaX: CGFloat { x }
    override var scrollingDeltaY: CGFloat { y }
    override var hasPreciseScrollingDeltas: Bool { precise }
    override var isDirectionInvertedFromDevice: Bool { inverted }
    override var timestamp: TimeInterval { time }
    override var magnification: CGFloat { scale }
    override var deltaX: CGFloat { x }
    override var deltaY: CGFloat { y }
}

final class PhotoPagingTests: WallTestCase {
    @MainActor
    private func detail() throws -> BrowserController {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        window.setFrame(NSRect(x: 50, y: 70, width: 1120, height: 700), display: false)
        window.makeKeyAndOrderFront(nil)
        browser.open(library)
        XCTAssertTrue(spin { !browser.scanning && browser.session.displayableIndices.count == 12 })
        browser.session.selectFirst()
        browser.openSelection()
        window.layoutIfNeeded()
        XCTAssertTrue(spin { browser.detailTransitionForTesting == nil && browser.canvas.displayedImage != nil })
        return browser
    }

    @MainActor
    private func scroll(_ canvas: ImageCanvas, _ phase: NSEvent.Phase, _ x: CGFloat, y: CGFloat = 0,
                        time: TimeInterval, momentum: NSEvent.Phase = []) {
        canvas.handleScroll(dx: x, dy: y, precise: true, phase: phase, momentum: momentum,
                            timestamp: time, inverted: true, anchor: .zero)
    }

    @MainActor
    func testPreviewStopsUnderFingersAndOnlyReleaseCommitsOnce() throws {
        let b = try detail()
        defer { b.window?.orderOut(nil) }
        let canvas = b.canvas, pager = b.singleControllerForTesting.pager
        let first = b.index, title = b.window?.title, image = canvas.displayedImage
        let next = try XCTUnwrap(b.session.adjacentItem(1))
        XCTAssertTrue(spin { b.pipeline.cachedPreview(index: next) != nil })
        let misses = b.pipeline.cacheMisses
        let shift = -pager.bounds.width * 0.42
        scroll(canvas, .began, -4, time: 1)
        scroll(canvas, .changed, shift + 4, time: 1.05)
        XCTAssertEqual(pager.neighborForTesting.0, b.session.item(at: next))
        XCTAssertTrue(pager.neighborForTesting.1.contents as AnyObject? === b.pipeline.cachedPreview(index: next)?.image)
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        let shown = try XCTUnwrap(pager.layer?.presentation()?.sublayerTransform.m41)
        XCTAssertEqual(shown, shift, accuracy: 0.5)
        XCTAssertLessThan(try XCTUnwrap(pager.neighborForTesting.1.presentation()).frame.minX + shown, pager.bounds.width)
        scroll(canvas, .stationary, 0, time: 2)
        RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        XCTAssertEqual(try XCTUnwrap(pager.layer?.presentation()).sublayerTransform.m41, shown, accuracy: 0.5)
        XCTAssertEqual(b.index, first)
        XCTAssertEqual(title, b.window?.title)
        XCTAssertTrue(image === canvas.displayedImage)
        XCTAssertEqual(b.pipeline.cacheMisses, misses)
        scroll(canvas, .changed, -shift - 5, time: 2.1)
        scroll(canvas, .ended, 0, time: 2.11)
        XCTAssertEqual(b.index, first)
        XCTAssertTrue(spin { pager.offset == 0 && pager.neighborForTesting.1.superlayer == nil })
        scroll(canvas, .began, shift, time: 3)
        scroll(canvas, .ended, 0, time: 3.5)
        XCTAssertEqual(b.index, next)
        XCTAssertEqual(b.window?.title, b.session.current?.name)
        XCTAssertEqual(canvas.displayedURL, b.session.currentURL)
        scroll(canvas, [], -600, time: 3.52, momentum: .began)
        scroll(canvas, [], -100, time: 3.53, momentum: .changed)
        scroll(canvas, .changed, -600, time: 3.89)
        scroll(canvas, .ended, 0, time: 4)
        XCTAssertEqual(b.index, next)
        XCTAssertTrue(spin { pager.offset == 0 })
    }

    @MainActor
    func testShortFlickCanBeCaughtInReverseAndBothBoundariesResist() throws {
        let b = try detail()
        defer { b.window?.orderOut(nil) }
        let canvas = b.canvas, pager = b.singleControllerForTesting.pager, first = b.index
        scroll(canvas, .began, 600, time: 1)
        XCTAssertTrue((1...96).contains(pager.offset))
        XCTAssertNil(pager.neighborForTesting.0)
        scroll(canvas, .ended, 0, time: 1.1)
        XCTAssertTrue(spin { pager.offset == 0 })
        XCTAssertEqual(b.index, first)
        scroll(canvas, .began, -3, time: 2)
        scroll(canvas, .changed, -26, time: 2.012)
        scroll(canvas, .ended, 0, time: 2.02)
        XCTAssertNotEqual(b.index, first)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let start = pager.offset
            XCTAssertTrue(spin { pager.offset < start && pager.offset > 30 })
            let pickup = pager.offset
            scroll(canvas, .began, 5, time: 2.1)
            XCTAssertEqual(pager.offset, pickup + 5, accuracy: 0.5)
        } else { scroll(canvas, .began, 5, time: 2.1) }
        scroll(canvas, .changed, 260, time: 2.15)
        scroll(canvas, .ended, 0, time: 2.17)
        XCTAssertEqual(b.index, first)
        b.session.selectLast()
        let last = b.index
        scroll(canvas, .began, -500, time: 3)
        XCTAssertTrue((-96 ... -1).contains(pager.offset))
        scroll(canvas, .ended, 0, time: 3.05)
        XCTAssertTrue(spin { pager.offset == 0 })
        XCTAssertEqual(b.index, last)
    }

    @MainActor
    func testConsecutiveFlicksRetainTheTrailingEdgeAndReleaseIt() throws {
        let b = try detail()
        defer { b.window?.orderOut(nil) }
        let c = b.canvas, pager = b.singleControllerForTesting.pager
        let first = try XCTUnwrap(b.session.current)
        let index = b.index
        for start in [1.0, 1.04] {
            scroll(c, .began, -4, time: start)
            scroll(c, .changed, -27, time: start + 0.012)
            XCTAssertFalse(b.hasFileFocus, "拖出另一张照片时不能误删标题仍指向的文件")
            scroll(c, .ended, 0, time: start + 0.018)
        }
        XCTAssertEqual(b.index, index + 2)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            XCTAssertEqual(pager.trailingForTesting, first)
            XCTAssertGreaterThan(pager.offset, pager.bounds.width)
        }
        XCTAssertTrue(spin { pager.offset == 0 && pager.trailingForTesting == nil })
        XCTAssertNil(pager.neighborForTesting.1.contents)
        XCTAssertEqual(c.displayedURL, b.session.currentURL)
    }

    @MainActor
    func testPortraitEntersBeforeItsLetterboxWouldBeVisible() throws {
        let b = try detail()
        defer { b.window?.orderOut(nil) }
        let c = b.canvas, pager = b.singleControllerForTesting.pager
        let portrait = try writeJPEG(root.appendingPathComponent("tall.jpg"), width: 450, height: 900)
        let preview = try PreviewDecoder.decode(url: portrait, maxPixelSize: 450)
        scroll(c, .began, -125, time: 1)
        let (candidate, layer) = pager.neighborForTesting
        pager.upgrade(try XCTUnwrap(candidate), image: preview.image)
        let frame = BrowserTransitionSource.imageRect(for: preview.image, in: layer.frame, fill: false)
        XCTAssertLessThan(frame.minX + pager.offset, pager.bounds.width - 10)
        XCTAssertEqual(pager.offset, -125)
        scroll(c, .cancelled, 0, time: 1.1)
        XCTAssertTrue(spin { pager.neighborForTesting.1.contents == nil })
    }

    @MainActor
    func testSlowReadFailureAndLatePixelsCannotOwnAnotherPage() throws {
        let session = BrowserSession()
        session.load(library)
        XCTAssertTrue(spin { !session.isLoading })
        session.selectFirst()
        let first = try XCTUnwrap(session.currentURL)
        let next = try XCTUnwrap(session.adjacentItem(1))
        let ready = try PreviewDecoder.decode(url: first, maxPixelSize: 120)
        let gate = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var requests: [URL] = []
        let pipeline = PreviewPipeline { url, _ in
            let firstRequest = lock.withLock { requests.append(url); return requests.count == 1 }
            if url == first {
                if firstRequest { _ = gate.wait(timeout: .now() + 3) }
                return ready
            }
            throw CocoaError(.fileReadCorruptFile)
        }
        pipeline.setMemoryPressure(.warning)
        let detail = SinglePhotoViewController(session: session, pipeline: pipeline)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 640),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.contentViewController = detail
        window.setContentSize(NSSize(width: 900, height: 640))
        window.orderFront(nil)
        defer { gate.signal(); detail.setThumbnailsAllowed(false); window.orderOut(nil) }
        detail.setThumbnailsAllowed(true)
        session.onChange = { [weak detail] in detail?.showSelection() }
        window.layoutIfNeeded()
        detail.showSelection()
        XCTAssertTrue(spin { lock.withLock { requests.count == 1 } })
        let canvas = detail.canvas
        XCTAssertNil(canvas.displayedImage)
        scroll(canvas, .began, -200, time: 1)
        for i in 1...120 { scroll(canvas, .changed, i % 2 == 0 ? -340 : 340, time: 1 + Double(i) / 120) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        XCTAssertEqual(lock.withLock { requests }, [first])
        XCTAssertEqual(detail.pager.neighborForTesting.0, session.item(at: next))
        XCTAssertNil(detail.pager.neighborForTesting.1.contents)
        scroll(canvas, .ended, 0, time: 2.4)
        XCTAssertEqual(session.selection.first, next)
        gate.signal()
        XCTAssertTrue(spin { lock.withLock { requests.count == 2 } && detail.visibleNoticeForTesting != nil &&
            detail.visibleNoticeForTesting != L("正在读取原图…") })
        XCTAssertNil(canvas.displayedImage, "迟来的旧图不能覆盖读取失败的新文件")
        scroll(canvas, .began, 230, time: 3)
        scroll(canvas, .ended, 0, time: 3.2)
        XCTAssertEqual(session.currentURL, first)
        XCTAssertTrue(spin { canvas.displayedURL == first })
    }

    @MainActor
    func testCancellationDiagonalPauseAndFocusLossDiscardTheSequence() throws {
        let b = try detail()
        defer { b.window?.orderOut(nil) }
        let c = b.canvas, pager = b.singleControllerForTesting.pager, first = b.index
        scroll(c, .began, -24, y: 21, time: 1)
        scroll(c, .changed, -500, time: 1.1)
        XCTAssertFalse(pager.isTracking)
        scroll(c, .ended, 0, time: 1.2)
        scroll(c, .began, -10, time: 2)
        scroll(c, .changed, -35, time: 2.01)
        scroll(c, .ended, 0, time: 3)
        XCTAssertEqual(b.index, first, "停顿后不使用过期速度")
        scroll(c, .began, -500, time: 4)
        scroll(c, .cancelled, 0, time: 4.1)
        XCTAssertTrue(spin { pager.offset == 0 })
        XCTAssertEqual(b.index, first)
        scroll(c, .began, -250, time: 5)
        b.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
        scroll(c, .changed, -300, time: 5.1)
        scroll(c, .ended, 0, time: 5.2)
        XCTAssertEqual(pager.offset, 0)
        XCTAssertEqual(b.index, first)
        scroll(c, .began, -250, time: 6)
        b.session.setSort(key: .name, ascending: false)
        let selected = b.session.currentURL
        scroll(c, .ended, 0, time: 6.2)
        XCTAssertEqual(b.session.currentURL, selected)
        XCTAssertNil(pager.neighborForTesting.0)
    }

    @MainActor
    func testInterruptedCloseWithColdWallCanReopenAndZoomButNotLendPixelsToAnotherFile() throws {
        let b = try detail()
        let grid = b.gridController
        defer { b.window?.orderOut(nil) }
        // Remove all synchronous sources independent of timing or cache warmth.
        let previous = try XCTUnwrap(b.canvas.displayedImage)
        let original = try XCTUnwrap(b.session.current)
        b.singleControllerForTesting.backdropProvider = nil
        grid.thumbnails.diskCache = nil
        ThumbnailMemoryStore.shared.removeAll()
        grid.forgetRenderedThumbnails()
        func closeAndScroll() {
            b.goBack()
            let event = SampleGesture()
            let host = b.contentHostForTesting
            event.point = host.convert(CGPoint(x: host.bounds.midX, y: host.bounds.midY), to: nil)
            event.y = -20
            XCTAssertFalse(b.routeInput(event))
            event.stagePhase = .ended
            XCTAssertFalse(b.routeInput(event))
            XCTAssertNil(b.detailTransitionForTesting)
        }
        closeAndScroll()
        b.openSelection()
        XCTAssertTrue(b.canvas.displayedImage === previous)
        XCTAssertEqual(b.canvas.displayedURL, original.url)
        b.canvas.setZoom(2)
        XCTAssertEqual(b.canvas.zoom, 2)
        closeAndScroll()
        b.session.step(1)
        XCTAssertNotEqual(b.session.current, original)
        b.openSelection()
        XCTAssertFalse(b.canvas.displayedImage === previous)
        XCTAssertNotEqual(b.canvas.displayedURL, original.url)
        XCTAssertTrue(spin { b.canvas.displayedURL == b.session.currentURL })
    }

    @MainActor
    func testWindowProtectsOpeningFromGridInertiaAndKeepsEdgeWheelZoom() throws {
        let b = try detail()
        defer { b.window?.orderOut(nil) }
        b.goBack()
        let window = try XCTUnwrap(b.window)
        let event = SampleGesture()
        let host = b.contentHostForTesting
        event.point = host.convert(CGPoint(x: host.bounds.midX, y: host.bounds.midY), to: nil)
        event.y = -25
        XCTAssertFalse(b.routeInput(event))
        event.stagePhase = .ended
        XCTAssertFalse(b.routeInput(event))
        b.openSelection()
        let opening = b.detailTransitionForTesting
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            XCTAssertTrue(spin { b.canvas.displayedImage != nil })
        } else {
            XCTAssertNotNil(opening)
            XCTAssertNotNil(b.canvas.displayedImage, "从未完成的收起过渡直接展开时必须立刻有像素")
        }
        let index = b.index
        event.inertia = .changed
        event.stagePhase = []
        event.x = -500
        window.sendEvent(event)
        XCTAssertTrue(b.detailTransitionForTesting === opening)
        XCTAssertEqual(b.index, index)
        XCTAssertEqual(b.canvas.zoom, 1)
        event.point = b.canvas.convert(CGPoint(x: b.canvas.bounds.width - 14, y: b.canvas.bounds.midY), to: nil)
        event.inertia = []
        event.inverted = true
        event.x = 0
        event.y = -3
        window.sendEvent(event)
        XCTAssertNil(b.detailTransitionForTesting)
        XCTAssertGreaterThan(b.canvas.zoom, 1)
        XCTAssertEqual(b.index, index)
    }
}

final class GridPinchTests: WallTestCase {
    @MainActor
    private func wall() throws -> BrowserController {
        let folder = root.appendingPathComponent("Contact sheet", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = try writeJPEG(folder.appendingPathComponent("Frame1.jpg"), width: 330, height: 220)
        for i in 2...165 { try fm.copyItem(at: url, to: folder.appendingPathComponent("Frame\(i).jpg")) }
        let b = BrowserController()
        let window = try XCTUnwrap(b.window)
        window.setFrame(NSRect(x: 30, y: 50, width: 1120, height: 700), display: false)
        window.makeKeyAndOrderFront(nil)
        b.open(folder)
        XCTAssertTrue(spin { !b.scanning && b.session.items.count == 165 && b.gridController.thumbnail(at: 4) != nil })
        window.layoutIfNeeded()
        return b
    }

    @MainActor
    private func send(_ b: BrowserController, _ phase: NSEvent.Phase, _ amount: CGFloat = 0) {
        let event = SampleGesture()
        event.kind = .magnify
        event.stagePhase = phase
        event.scale = amount
        let host = b.contentHostForTesting
        event.point = host.convert(CGPoint(x: host.bounds.midX, y: host.bounds.midY), to: nil)
        b.window?.sendEvent(event)
    }

    func testHysteresisAndReversalAtEveryTier() {
        for width: CGFloat in [600, 1024, 1600] {
            var pinch = GridMagnification(.nine, width: width)
            pinch.add(0.23)
            XCTAssertEqual(pinch.target, .nine)
            pinch.add(0.08)
            XCTAssertEqual(pinch.target, .seven)
            pinch.add(-0.10)
            XCTAssertEqual(pinch.target, .seven)
            pinch.add(-0.11)
            XCTAssertEqual(pinch.target, .nine)
            pinch.add(0.88)
            XCTAssertEqual(pinch.target, .five)
            pinch.add(1.5)
            XCTAssertEqual(pinch.target, .three)
            pinch.add(-2.48)
            XCTAssertEqual(pinch.target, .nine)
            XCTAssertEqual(pinch.scale, 1, accuracy: 0.0001)
        }
    }

    func testThumbnailSizeDrivesTierIndependentOfEventFrequency() {
        for width: CGFloat in [600, 1024, 1600] {
            for start in GridZoom.allCases {
                for delta: CGFloat in [-0.94, -0.45, -0.20, 0.20, 0.45, 0.75, 1.1, 2.5] {
                    var single = GridMagnification(start, width: width)
                    single.add(delta)
                    var fine = GridMagnification(start, width: width)
                    var previous: CGFloat = 1
                    for _ in 0..<120 {
                        fine.add(delta / 120)
                        XCTAssertGreaterThanOrEqual((fine.scale - previous) * delta, 0)
                        previous = fine.scale
                    }
                    XCTAssertEqual(single.scale, fine.scale, accuracy: 1e-8)
                    XCTAssertEqual(single.target, fine.target)
                    if abs(delta) <= 0.20 { XCTAssertEqual(single.target, start) }
                    if abs(delta) == 0.45 { XCTAssertLessThanOrEqual(abs(single.target.rawValue - start.rawValue), 1) }
                    if delta == -0.94 { XCTAssertEqual(single.target, .nine) }
                    if delta == 2.5 { XCTAssertEqual(single.target, .three) }
                    fine.add(-delta)
                    XCTAssertEqual(fine.target, start)
                    XCTAssertEqual(fine.scale, 1, accuracy: 1e-8)
                }
            }
        }
    }

    @MainActor
    func testContinuousPresentationHoldsAndCancelsWithoutChangingCellsOrDemand() throws {
        let b = try wall()
        defer { b.window?.orderOut(nil) }
        let grid = b.gridController, collection = grid.collection
        let clip = try XCTUnwrap(collection.enclosingScrollView?.contentView)
        let start = clip.bounds, count = grid.fullReloadCountForTesting
        let cells = Set(collection.visibleItems().map(ObjectIdentifier.init))
        let demand = grid.thumbnails.wantedIndicesForTesting
        XCTAssertGreaterThan(clip.contentInsets.top, 0)
        XCTAssertEqual(start.minY, -clip.contentInsets.top, accuracy: 0.5)
        send(b, .began)
        var timings: [Double] = []
        for i in 1...120 {
            let before = CACurrentMediaTime()
            send(b, .changed, -0.0035)
            timings.append((CACurrentMediaTime() - before) * 1_000_000)
            if i.isMultiple(of: 24) {
                RunLoop.main.run(until: Date().addingTimeInterval(0.035))
                XCTAssertEqual(clip.bounds, start)
                let shown = try XCTUnwrap(collection.layer?.presentation()?.sublayerTransform)
                XCTAssertEqual(shown.m11, grid.pinch.scale, accuracy: 0.002)
                XCTAssertLessThan(shown.m11, 1)
            }
        }
        print("PERF GRID_WINDOW_US n=\(timings.count) p50=\(timings.sorted()[60]) p95=\(timings.sorted()[114]) max=\(timings.max()!)")
        XCTAssertEqual(grid.zoom, .five)
        XCTAssertEqual(grid.pinch.gesture?.target, .seven, "中等捏合不可从五列直接跳到九列")
        XCTAssertEqual(grid.pinch.scale, 1 - 0.42 * 0.56, accuracy: 0.001)
        let held = try XCTUnwrap(collection.layer?.presentation()?.sublayerTransform)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(try XCTUnwrap(collection.layer?.presentation()?.sublayerTransform.m11), held.m11, accuracy: 0.001)
        send(b, .changed, 1.15)
        XCTAssertEqual(grid.pinch.gesture?.target, .three)
        send(b, .cancelled)
        XCTAssertTrue(spin { grid.pinch.scale == 1 })
        XCTAssertEqual(grid.zoom, .five)
        XCTAssertEqual(grid.fullReloadCountForTesting, count)
        XCTAssertEqual(clip.bounds, start)
        XCTAssertEqual(grid.thumbnails.wantedIndicesForTesting, demand)
        XCTAssertEqual(Set(collection.visibleItems().map(ObjectIdentifier.init)), cells)
        XCTAssertTrue(CATransform3DIsIdentity(try XCTUnwrap(collection.layer?.sublayerTransform)))
    }

    @MainActor
    func testOneReloadAcrossThreeTiersKeepsRecentSelectionAndNoGhostCells() throws {
        let b = try wall()
        defer { b.window?.orderOut(nil) }
        let grid = b.gridController, collection = grid.collection
        grid.setZoom(.nine)
        let scroll = try XCTUnwrap(collection.enclosingScrollView)
        let layout = try XCTUnwrap(collection.collectionViewLayout as? GridLayout)
        _ = collection.onClick?(0, [])
        _ = collection.onClick?(22, .command)
        let sequence = b.session.items.map(\.url)
        var seen = collection.visibleItems().compactMap { $0 as? MediaGridItem }
        let reloads = grid.fullReloadCountForTesting
        send(b, .began)
        for _ in 0..<100 { send(b, .changed, 0.025) }
        XCTAssertEqual(grid.fullReloadCountForTesting, reloads)
        let path = IndexPath(item: 22, section: 0)
        let prior = try XCTUnwrap(collection.item(at: path) as? MediaGridItem)
        let source = try XCTUnwrap(prior.displayedPhotoArea(in: grid.view))
        send(b, .ended)
        XCTAssertEqual(grid.fullReloadCountForTesting, reloads + 1)
        XCTAssertEqual(grid.zoom, .three)
        XCTAssertFalse(grid.hasActiveZoomTransitionForTesting, "捏合松手不得把两面墙叠起来")
        let anchor = try XCTUnwrap(collection.item(at: path) as? MediaGridItem)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let start = try XCTUnwrap(anchor.displayedPhotoArea(in: grid.view))
            XCTAssertEqual(start.midX, source.midX, accuracy: 1)
            XCTAssertEqual(start.midY, source.midY, accuracy: 1)
            XCTAssertEqual(start.width, source.width, accuracy: 1)
        }
        XCTAssertEqual(b.session.selection, [0,22])
        XCTAssertEqual(b.session.items.map(\.url), sequence)
        XCTAssertEqual(collection.numberOfItems(inSection: 0), sequence.count)
        let landed = scroll.contentView.bounds
        let viewport = BrowserTransitionSource.viewport(of: scroll, in: collection)
        XCTAssertTrue(viewport.insetBy(dx: -1, dy: -1).contains(layout.photoAreaFrame(at: 22)))
        var previousWidth = source.width
        for _ in 0..<17 {
            let area = try XCTUnwrap(anchor.displayedPhotoArea(in: grid.view))
            XCTAssertGreaterThanOrEqual(area.width, previousWidth - 1)
            if area.width + 1 < layout.photoArea {
                XCTAssertFalse(anchor.view.clipsToBounds)
                XCTAssertEqual(anchor.view.layer?.masksToBounds, false)
            }
            previousWidth = area.width
            seen += collection.visibleItems().compactMap { $0 as? MediaGridItem }
            var checked = Set<ObjectIdentifier>()
            for cell in seen where checked.insert(ObjectIdentifier(cell)).inserted &&
                cell.view.isDescendant(of: collection) && !cell.view.isHiddenOrHasHiddenAncestor {
                let frame = cell.view.convert(cell.view.bounds, to: collection)
                guard frame.intersects(viewport), let url = cell.representedURL else { continue }
                let index = try XCTUnwrap(sequence.firstIndex(of: url))
                let expected = layout.photoAreaFrame(at: index)
                XCTAssertEqual(frame.width, expected.width, accuracy: 1)
                XCTAssertEqual(frame.minY, expected.minY, accuracy: 1)
                XCTAssertEqual(cell.view.layer?.presentation()?.frame.width ?? frame.width, expected.width, accuracy: 1)
            }
            XCTAssertEqual(scroll.contentView.bounds, landed)
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertEqual(previousWidth, layout.photoArea, accuracy: 1)
        send(b, .began, -0.94)
        send(b, .ended)
        XCTAssertEqual(grid.zoom, .nine)
        XCTAssertEqual(scroll.contentView.bounds.minY, -scroll.contentView.contentInsets.top, accuracy: 0.5)
        XCTAssertEqual(b.session.selection, [0,22])
    }

    @MainActor
    func testCatchingAReflowDoesNotFreezeTheAnchorOverAnotherRow() throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        let b = try wall()
        defer { b.window?.orderOut(nil) }
        let grid = b.gridController, cv = grid.collection
        grid.setZoom(.nine)
        _ = cv.onClick?(20, [])
        send(b, .began, 2.5)
        send(b, .ended)
        let tile = try XCTUnwrap(cv.item(at: IndexPath(item: 20, section: 0)) as? MediaGridItem)
        let layer = try XCTUnwrap(tile.view.layer)
        let start = layer.sublayerTransform.m11
        XCTAssertTrue(spin { layer.sublayerTransform.m11 > start && layer.sublayerTransform.m11 < 1 })
        let caught = try XCTUnwrap(tile.displayedPhotoArea(in: grid.view))
        send(b, .began)
        XCTAssertEqual(tile.displayedPhotoArea(in: grid.view), caught)
        send(b, .changed, -0.17)
        XCTAssertTrue(CATransform3DIsIdentity(layer.sublayerTransform))
        XCTAssertEqual(layer.zPosition, 0)
        XCTAssertLessThan(grid.pinch.scale, 1)
        send(b, .changed, 0.15)
        XCTAssertTrue(CATransform3DIsIdentity(layer.sublayerTransform))
        send(b, .cancelled)
        XCTAssertTrue(spin { grid.pinch.scale == 1 && tile.view.clipsToBounds })
        XCTAssertEqual(grid.zoom, .three)
        XCTAssertEqual(b.session.selection, [20])
    }

    @MainActor
    func testGridInertiaCannotDisplacePinchAndRapidRoundTripsNeverDrift() throws {
        let b = try wall()
        defer { b.window?.orderOut(nil) }
        let grid = b.gridController, collection = grid.collection
        let scroll = try XCTUnwrap(collection.enclosingScrollView)
        let initial = try XCTUnwrap(collection.collectionViewLayout as? GridLayout)
        XCTAssertEqual(initial.collectionViewContentSize.width, scroll.contentView.bounds.width, accuracy: 0.5)
        grid.scrollToOffsetForTesting(991)
        let start = scroll.contentView.bounds
        let first = grid.visibleIndexes.first
        let wheel = SampleGesture()
        wheel.point = grid.view.convert(CGPoint(x: 270, y: 200), to: nil)
        XCTAssertFalse(b.routeInput(wheel))
        wheel.stagePhase = .ended
        XCTAssertFalse(b.routeInput(wheel))
        wheel.stagePhase = []
        wheel.inertia = .changed
        wheel.y = -470
        for _ in 0..<4 {
            send(b, .began, -0.45)
            XCTAssertTrue(b.routeInput(wheel))
            send(b, .ended)
            XCTAssertEqual(grid.zoom, .seven)
            send(b, .began, 0.50)
            send(b, .ended)
            XCTAssertEqual(grid.zoom, .five)
            XCTAssertEqual(scroll.contentView.bounds.minY, start.minY, accuracy: 0.5)
            XCTAssertEqual(grid.visibleIndexes.first, first)
        }
        send(b, .began, 0.22)
        send(b, .cancelled)
        let currentScale = grid.pinch.scale
        send(b, .began)
        XCTAssertEqual(grid.pinch.scale, currentScale, accuracy: 0.01)
        send(b, .changed, -0.25)
        b.window?.setContentSize(NSSize(width: 1000, height: 640))
        b.window?.layoutIfNeeded()
        send(b, .ended)
        XCTAssertEqual(grid.zoom, .five)
        XCTAssertNil(grid.pinch.gesture)
        XCTAssertEqual(grid.pinch.scale, 1)
        b.stepZoomForTesting(1)
        XCTAssertEqual(grid.zoom, .three)
        XCTAssertTrue(grid.visibleIndexes.contains(try XCTUnwrap(first)))
    }
}

final class CanvasGestureTests: WallTestCase {
    @MainActor
    private func makeCanvas() throws -> (NSWindow, ImageCanvas) {
        let bounds = NSRect(x: 60, y: 60, width: 780, height: 520)
        let window = NSWindow(contentRect: bounds, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        let canvas = ImageCanvas(frame: bounds)
        window.contentView = canvas
        window.orderFront(nil)
        window.layoutIfNeeded()
        let url = library.appendingPathComponent("Photo1.jpg")
        let tiny = try PreviewDecoder.decode(url: url, maxPixelSize: 500)
        canvas.display(tiny.image, url: url, sourcePixelSize: CGSize(width: 4700, height: 3133))
        return (window, canvas)
    }

    @MainActor
    private func content(_ point: CGPoint, _ canvas: ImageCanvas) -> CGPoint {
        let frame = canvas.imageFrame
        return CGPoint(x: (point.x - frame.minX) / frame.width, y: (point.y - frame.minY) / frame.height)
    }

    @MainActor
    func testPixelZoomUsesBackingScaleAndRetainsTheInspectionPointOnUpgrade() throws {
        let (w, c) = try makeCanvas()
        defer { w.orderOut(nil) }
        let anchor = CGPoint(x: 470, y: 222)
        let focal = content(anchor, c)
        let event = SampleGesture()
        event.kind = .smartMagnify
        event.point = c.convert(anchor, to: nil)
        c.smartMagnify(with: event)
        XCTAssertEqual(c.imageFrame.width * w.backingScaleFactor, 4700, accuracy: 1)
        XCTAssertEqual(content(anchor, c).x, focal.x, accuracy: 0.001)
        XCTAssertEqual(content(anchor, c).y, focal.y, accuracy: 0.001)
        let before = c.observationCenter
        let larger = try PreviewDecoder.decode(url: try XCTUnwrap(c.displayedURL), maxPixelSize: 1200)
        c.display(larger.image, resetTransform: false, url: c.displayedURL, sourcePixelSize: c.sourcePixelSize)
        XCTAssertEqual(c.observationCenter.x, before.x, accuracy: 0.0001)
        XCTAssertEqual(c.observationCenter.y, before.y, accuracy: 0.0001)
        XCTAssertEqual(c.displayedImage?.width, 1200)
        XCTAssertEqual(c.pixelZoom ?? 0, c.zoom, accuracy: 0.01)
        c.smartMagnify(with: event)
        XCTAssertEqual(c.zoom, 1)
        XCTAssertEqual(c.pan, .zero)
        c.display(larger.image)
        XCTAssertNil(c.pixelZoom, "不能从当前预览反推原始像素")
        c.smartMagnify(with: event)
        XCTAssertEqual(c.zoom, 2)
    }

    @MainActor
    func testRoundingInSmallPreviewDoesNotSoftenActualPixelsOrLeaveAStaleReadout() throws {
        let shot = try writeJPEG(root.appendingPathComponent("focus.jpg"), width: 3000, height: 2000)
        let b = BrowserController()
        let w = try XCTUnwrap(b.window)
        w.setFrame(CGRect(x: 50, y: 60, width: 1120, height: 700), display: false)
        w.makeKeyAndOrderFront(nil)
        defer { w.orderOut(nil) }
        b.open(root)
        XCTAssertTrue(spin { !b.scanning })
        b.session.select(shot)
        b.openSelection()
        let c = b.canvas
        XCTAssertTrue(spin { c.pixelZoom != nil && b.detailTransitionForTesting == nil })
        let item = NSMenuItem(title: "", action: #selector(BrowserController.showActualPixels), keyEquivalent: "")
        XCTAssertTrue(b.validateMenuItem(item))
        b.showActualPixels()
        let scale = w.backingScaleFactor
        XCTAssertEqual(c.imageFrame.width * scale, 3000, accuracy: 0.001)
        XCTAssertEqual(c.imageFrame.height * scale, 2000, accuracy: 0.001)
        XCTAssertTrue(spin { c.displayedImage?.width == 3000 })
        c.moveImage(dx: 15.19, dy: -5.37)
        let frame = c.imageFrame
        XCTAssertEqual(frame.width * scale, 3000, accuracy: 0.001)
        XCTAssertEqual(frame.height * scale, 2000, accuracy: 0.001)
        XCTAssertEqual(frame.minX * scale, (frame.minX * scale).rounded(), accuracy: 0.001)
        XCTAssertEqual(frame.minY * scale, (frame.minY * scale).rounded(), accuracy: 0.001)
        XCTAssertTrue(b.statusTextForTesting.contains("100%"))
        let event = SampleGesture()
        event.kind = .magnify
        event.point = c.convert(CGPoint(x: c.bounds.midX, y: c.bounds.midY), to: nil)
        event.scale = 0.27
        w.sendEvent(event)
        XCTAssertTrue(spin { b.statusTextForTesting.contains("127%") })
        event.stagePhase = .cancelled
        w.sendEvent(event)
        XCTAssertEqual(c.imageFrame, frame)
        XCTAssertTrue(b.statusTextForTesting.contains("100%"))
        b.fitToWindow()
        XCTAssertTrue(b.statusTextForTesting.isEmpty)
    }

    @MainActor
    func testPinchDirectionCancellationAndWindowResizeDuringGesture() throws {
        let (w, c) = try makeCanvas()
        defer { w.orderOut(nil) }
        c.setZoom(2)
        c.moveImage(dx: 64, dy: -54)
        let originalCenter = c.observationCenter
        let f = SampleGesture()
        f.kind = .magnify
        let anchor = CGPoint(x: 457, y: 241)
        f.point = c.convert(anchor, to: nil)
        let initial = content(anchor, c)
        c.magnify(with: f)
        f.stagePhase = .changed
        f.scale = 0.3
        c.magnify(with: f)
        XCTAssertEqual(c.zoom, 2.6, accuracy: 0.001)
        XCTAssertEqual(content(anchor,c).x, initial.x, accuracy: 0.001)
        XCTAssertEqual(content(anchor,c).y, initial.y, accuracy: 0.001)
        f.scale = -0.3
        c.magnify(with: f)
        XCTAssertEqual(c.zoom, 2, accuracy: 0.001)
        XCTAssertEqual(c.pan.x, 64, accuracy: 0.01)
        f.scale = 0.4
        c.magnify(with: f)
        let before = c.observationCenter
        w.setContentSize(NSSize(width: 1000, height: 690))
        w.layoutIfNeeded()
        XCTAssertEqual(c.observationCenter.x, before.x, accuracy: 0.001)
        XCTAssertEqual(c.observationCenter.y, before.y, accuracy: 0.001)
        let resized = c.imageFrame
        f.scale = 0
        c.magnify(with: f)
        XCTAssertEqual(c.imageFrame.midX, resized.midX, accuracy: 0.01)
        XCTAssertEqual(c.imageFrame.midY, resized.midY, accuracy: 0.01)
        f.stagePhase = .cancelled
        c.magnify(with: f)
        XCTAssertEqual(c.zoom, 2)
        XCTAssertEqual(c.observationCenter.x, originalCenter.x, accuracy: 0.001)
        XCTAssertEqual(c.observationCenter.y, originalCenter.y, accuracy: 0.001)
        XCTAssertFalse(c.isMagnifying)
    }

    @MainActor
    func testPanUsesMomentumBouncesOnceAndNeverConvertsToPaging() throws {
        let (w,c) = try makeCanvas()
        defer { w.orderOut(nil) }
        let scroll = SampleGesture()
        c.setZoom(2)
        scroll.x = 50
        scroll.y = 23
        c.scrollWheel(with: scroll)
        XCTAssertEqual(c.pan, CGPoint(x: 50, y: -23))
        scroll.stagePhase = .ended
        scroll.x = 0
        scroll.y = 0
        c.scrollWheel(with: scroll)
        scroll.stagePhase = []
        scroll.inertia = .began
        scroll.x = 30
        c.scrollWheel(with: scroll)
        XCTAssertEqual(c.pan.x, 80, accuracy: 0.01)
        scroll.inertia = .changed
        scroll.x = 1000
        c.scrollWheel(with: scroll)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            XCTAssertGreaterThan(c.imageFrame.minX, 0)
            XCTAssertLessThanOrEqual(c.imageFrame.minX, 24)
        }
        XCTAssertTrue(spin { abs(c.imageFrame.minX) < 0.01 })
        c.scrollWheel(with: scroll)
        XCTAssertEqual(c.imageFrame.minX, 0, accuracy: 0.01, "惯性尾部不能反复拉开边界")
        c.setZoom(1)
        c.scrollWheel(with: scroll)
        XCTAssertEqual(c.pan, .zero)
        c.setZoom(2)
        scroll.inertia = []
        scroll.stagePhase = .began
        c.scrollWheel(with: scroll)
        XCTAssertGreaterThan(c.imageFrame.minX, 0)
        let held = c.imageFrame.minX
        RunLoop.main.run(until: Date().addingTimeInterval(0.075))
        XCTAssertEqual(held, c.imageFrame.minX, accuracy: 0.01)
        scroll.stagePhase = .cancelled
        c.scrollWheel(with: scroll)
        XCTAssertEqual(c.pan, .zero)
        XCTAssertEqual(c.zoom, 2)

        let b = BrowserController()
        let window = try XCTUnwrap(b.window)
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        b.open(library)
        XCTAssertTrue(spin { !b.scanning && !b.session.items.isEmpty })
        b.session.selectFirst()
        b.openSelection()
        XCTAssertTrue(spin { b.canvas.displayedImage != nil && b.detailTransitionForTesting == nil })
        let index = b.index
        b.canvas.setZoom(2)
        scroll.point = b.canvas.convert(CGPoint(x: 50, y: 120), to: nil)
        scroll.stagePhase = .began
        scroll.x = -1200
        window.sendEvent(scroll)
        XCTAssertEqual(b.singleControllerForTesting.pager.offset, 0)
        b.fitToWindow()
        scroll.stagePhase = .changed
        window.sendEvent(scroll)
        scroll.stagePhase = .ended
        window.sendEvent(scroll)
        scroll.stagePhase = []
        scroll.inertia = .began
        window.sendEvent(scroll)
        XCTAssertEqual(b.index, index)
        XCTAssertEqual(b.canvas.zoom, 1)
        XCTAssertEqual(b.singleControllerForTesting.pager.offset, 0)
    }

    @MainActor
    func testHeldPinchIssuesOneUpgradeAndReturningToFitReusesSharpPixels() throws {
        let session = BrowserSession()
        session.load(library)
        XCTAssertTrue(spin { !session.isLoading })
        session.selectFirst()
        let url = try XCTUnwrap(session.currentURL)
        let small = try PreviewDecoder.decode(url: url, maxPixelSize: 320).image
        let large = try PreviewDecoder.decode(url: url, maxPixelSize: 1200).image
        let original = CGSize(width: 6400, height: 4267)
        let lock = NSLock()
        var requests = [Int]()
        let pipeline = PreviewPipeline { _, pixels in
            let first = lock.withLock { requests.append(pixels); return requests.count == 1 }
            return DecodedPreview(image: first ? small : large, sourcePixelSize: original)
        }
        pipeline.setMemoryPressure(.warning)
        let detail = SinglePhotoViewController(session: session, pipeline: pipeline)
        let w = NSWindow(contentRect: CGRect(x: 30, y: 60, width: 900, height: 600),
                         styleMask: .titled, backing: .buffered, defer: false)
        w.contentViewController = detail
        w.setContentSize(NSSize(width: 900, height: 600))
        w.orderFront(nil)
        defer { detail.setThumbnailsAllowed(false); w.orderOut(nil) }
        w.layoutIfNeeded()
        let c = detail.canvas
        var status = ""
        detail.onStatus = { status = $0 }
        detail.setThumbnailsAllowed(true)
        detail.showSelection()
        XCTAssertTrue(spin { c.displayedImage === small })
        let e = SampleGesture()
        e.kind = .magnify
        e.point = c.convert(CGPoint(x: 572, y: 241), to: nil)
        c.magnify(with: e)
        e.stagePhase = .changed
        e.scale = 0.01
        for _ in 0..<120 { c.magnify(with: e) }
        let inspected = c.observationCenter
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))
        XCTAssertEqual(lock.withLock { requests.count }, 1)
        XCTAssertTrue(c.displayedImage === small)
        e.stagePhase = .ended
        e.scale = 0
        c.magnify(with: e)
        XCTAssertTrue(spin { c.displayedImage === large })
        XCTAssertEqual(c.observationCenter.x, inspected.x, accuracy: 0.0001)
        XCTAssertEqual(c.observationCenter.y, inspected.y, accuracy: 0.0001)
        XCTAssertTrue(status.contains("6400×4267") && status.contains("1200×800"))
        XCTAssertEqual(lock.withLock { requests.count }, 2)
        c.setZoom(1)
        RunLoop.main.run(until: Date().addingTimeInterval(0.33))
        XCTAssertTrue(c.displayedImage === large)
        XCTAssertEqual(lock.withLock { requests.count }, 2)
        print("PERF ZOOM_REQUESTS \(lock.withLock { requests })")
    }
}

final class HistoryGestureTests: WallTestCase {
    private final class Tracker {
        var handler: FolderHistorySwipe.Handler?
        var bounds: ClosedRange<CGFloat>?
        func track(_ event: NSEvent, min: CGFloat, max: CGFloat, handler: @escaping FolderHistorySwipe.Handler) {
            self.handler = handler
            bounds = min...max
        }

        @discardableResult
        func call(_ amount: CGFloat, _ phase: NSEvent.Phase, done: Bool = false) -> Bool {
            var stop: ObjCBool = false
            handler?(amount, phase, done, &stop)
            return stop.boolValue
        }
    }

    @MainActor
    private func setupWindow() throws -> (BrowserController, Tracker, SampleGesture) {
        let b = BrowserController()
        let w = try XCTUnwrap(b.window)
        w.setFrame(NSRect(x: 50, y: 35, width: 1080, height: 690), display: false)
        w.makeKeyAndOrderFront(nil)
        b.open(library)
        XCTAssertTrue(spin { !b.scanning && b.gridController.thumbnail(at: 2) != nil })
        w.layoutIfNeeded()
        let tracker = Tracker()
        b.swipeTrackingEnabled = { true }
        b.historySwipe.track = tracker.track
        let e = SampleGesture()
        e.point = b.contentHostForTesting.convert(CGPoint(x: 140, y: 250), to: nil)
        e.x = 7
        return (b, tracker, e)
    }

    @MainActor
    func testBothDirectionsWaitForCompletionAndCancelledSwipeKeepsOriginalGroup() throws {
        let (b,t,e) = try setupWindow()
        defer { b.window?.orderOut(nil) }
        let child = library.appendingPathComponent("folder.jpg", isDirectory: true)
        b.open(child)
        XCTAssertTrue(spin { !b.scanning })
        XCTAssertTrue(b.routeInput(e))
        XCTAssertEqual(t.bounds, 0...1)
        t.call(0.07, .began)
        let card = try XCTUnwrap(b.historySwipe.cardForTesting)
        XCTAssertEqual(b.historySwipe.destination?.path, library.path)
        let left = card.frame.minX
        t.call(0.43, .changed)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { XCTAssertGreaterThan(card.frame.minX, left) }
        XCTAssertEqual(b.session.directory?.path, child.path)
        XCTAssertTrue(b.session.selection.isEmpty)
        t.call(0.45, .ended)
        XCTAssertEqual(b.session.directory?.path, child.path)
        t.call(1, [], done: true)
        XCTAssertNil(card.superview)
        XCTAssertTrue(spin { !b.scanning && b.session.directory?.path == self.library.path })
        b.session.setSelection([2,3])
        e.x = -11
        XCTAssertTrue(b.routeInput(e))
        XCTAssertEqual(t.bounds, -1...0)
        t.call(-0.25, .began)
        XCTAssertEqual(b.historySwipe.destination?.path, child.path)
        t.call(-0.1, .cancelled)
        t.call(-1, [], done: true)
        XCTAssertEqual(b.session.directory?.path, library.path)
        XCTAssertEqual(b.session.selection, [2,3])
        XCTAssertFalse(b.historySwipe.isTracking)
        XCTAssertTrue(b.routeInput(e))
        t.call(-0.4, .ended)
        t.call(-1, [], done: true)
        XCTAssertTrue(spin { !b.scanning && b.session.directory?.path == child.path })
        XCTAssertTrue(t.call(-1, [], done: true), "旧系统回调必须被终止")
    }

    @MainActor
    func testEmptyHistoryAndSwitchingModesInvalidateTrackingWithoutLosingNativeScroll() throws {
        let (b,t,e) = try setupWindow()
        defer { b.window?.orderOut(nil) }
        XCTAssertTrue(b.routeInput(e))
        XCTAssertEqual(t.bounds, 0...0)
        t.call(0.1, .changed)
        XCTAssertNil(b.historySwipe.destination)
        XCTAssertNotNil(b.historySwipe.cardForTesting)
        t.call(0, .cancelled, done: true)
        XCTAssertEqual(b.session.directory?.path, library.path)

        b.open(root)
        XCTAssertTrue(spin { !b.scanning })
        XCTAssertTrue(b.routeInput(e))
        t.call(0.43, .changed)
        let prior = try XCTUnwrap(b.historySwipe.cardForTesting)
        b.switchMode(.list)
        XCTAssertTrue(t.call(1, .ended, done: true))
        XCTAssertNil(prior.superview)
        XCTAssertEqual(b.session.directory?.path, root.path)
        XCTAssertFalse(b.routeInput(e))
        XCTAssertEqual(b.listController.table.enclosingScrollView?.hasHorizontalScroller, true)
        e.kind = .swipe
        XCTAssertFalse(b.routeInput(e))
        XCTAssertEqual(b.session.directory?.path, root.path)

        b.switchMode(.grid)
        e.kind = .scrollWheel
        e.x = 9; e.y = 12
        XCTAssertFalse(b.routeInput(e))
        e.stagePhase = .changed
        e.x = 600; e.y = 0
        XCTAssertFalse(b.routeInput(e), "斜向起步后不能换成文件夹历史")
        e.stagePhase = .ended
        XCTAssertFalse(b.routeInput(e))
        e.stagePhase = []
        e.inertia = .began
        XCTAssertFalse(b.routeInput(e))
        e.inertia = []
        e.stagePhase = .began
        b.swipeTrackingEnabled = { false }
        XCTAssertFalse(b.routeInput(e))
        XCTAssertFalse(b.historySwipe.isTracking)
        b.swipeTrackingEnabled = { true }
        e.flags = .shift
        XCTAssertFalse(b.routeInput(e))
        e.flags = []
        XCTAssertTrue(b.routeInput(e))
        b.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
        XCTAssertTrue(t.call(1, .ended, done: true))
        XCTAssertEqual(b.session.directory?.path, root.path)
    }
}

extension PhotoPagingTests {
    func testCoalescedFlickRequiresFreshHorizontalEvidence() {
        var one = SwipeMotion()
        one.move(dx: -36, dy: 1, time: 1)
        XCTAssertEqual(one.step(onReleaseAt: 1.022, width: 1200), 1)
        XCTAssertNil(one.step(onReleaseAt: 1.52, width: 1200))
        var micro = SwipeMotion()
        micro.move(dx: -10, dy: 1, time: 2)
        XCTAssertNil(micro.step(onReleaseAt: 2.002, width: 1200))
        var fromZero = SwipeMotion()
        fromZero.move(dx: 0, dy: 0, time: 3)
        fromZero.move(dx: 28, dy: 3, time: 3.016)
        XCTAssertEqual(fromZero.step(onReleaseAt: 3.02, width: 1200), -1)
        var reversed = SwipeMotion()
        reversed.move(dx: 310, dy: 0, time: 4)
        reversed.move(dx: -40, dy: 0, time: 4.02)
        XCTAssertNil(reversed.step(onReleaseAt: 4.03, width: 1200))
    }

    @MainActor
    func testPlaybackBetweenStillsKeepsWarmVersionedFramesUntilPressure() throws {
        let folder = root.appendingPathComponent("mixed", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let a = try writeJPEG(folder.appendingPathComponent("1.jpg"))
        try Data([0]).write(to: folder.appendingPathComponent("2.mov"))
        let c = try writeJPEG(folder.appendingPathComponent("3.jpg"))
        let session = BrowserSession()
        session.load(folder)
        XCTAssertTrue(spin { !session.isLoading })
        session.selectFirst()
        let lock = NSLock()
        var reads: [URL] = []
        let pipe = PreviewPipeline { url, edge in
            lock.withLock { reads.append(url) }
            return try PreviewDecoder.decode(url: url, maxPixelSize: edge)
        }
        let single = SinglePhotoViewController(session: session, pipeline: pipe)
        let w = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 900, height: 600),
                         styleMask: .titled, backing: .buffered, defer: false)
        w.contentViewController = single
        w.setContentSize(NSSize(width: 900, height: 600))
        w.orderFront(nil)
        w.layoutIfNeeded()
        single.setThumbnailsAllowed(true)
        defer { single.setThumbnailsAllowed(false); w.orderOut(nil) }
        session.onChange = { [weak single] in single?.showSelection() }
        single.showSelection()
        XCTAssertTrue(spin { pipe.cachedPreview(index: 0) != nil && pipe.cachedPreview(index: 2) != nil })
        let frameA = try XCTUnwrap(pipe.cachedPreview(index: 0)).image
        let frameC = try XCTUnwrap(pipe.cachedPreview(index: 2)).image
        session.step(1)
        XCTAssertNil(single.canvas.displayedImage)
        scroll(single.canvas, .began, -220, time: 1)
        XCTAssertTrue(single.pager.neighborForTesting.1.contents as AnyObject? === frameC)
        scroll(single.canvas, .changed, 550, time: 1.3)
        XCTAssertTrue(single.pager.neighborForTesting.1.contents as AnyObject? === frameA)
        scroll(single.canvas, .ended, 0, time: 1.6)
        XCTAssertTrue(single.canvas.displayedImage === frameA)
        XCTAssertEqual(session.currentURL, a)
        XCTAssertEqual(Set(lock.withLock { reads }), [a,c])
        XCTAssertEqual(lock.withLock { reads.count }, 2, "回滑和重选都不能重读原件")
        session.step(1)
        pipe.setMemoryPressure(.critical)
        scroll(single.canvas, .began, 220, time: 2)
        XCTAssertNil(single.pager.neighborForTesting.1.contents)
        scroll(single.canvas, .cancelled, 0, time: 2.1)
    }

    @MainActor
    func testPrefetchCanFillOnlyTheMatchingPageAndNoPendingFileActionTargetsIt() throws {
        let folder = root.appendingPathComponent("stills", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let first = try writeJPEG(folder.appendingPathComponent("1.jpg"))
        let second = try writeJPEG(folder.appendingPathComponent("2.jpg"), number: 7)
        let session = BrowserSession()
        session.load(folder)
        XCTAssertTrue(spin { !session.isLoading })
        session.selectFirst()
        let gate = DispatchSemaphore(value: 0)
        let pipe = PreviewPipeline { url, edge in
            if url == second { _ = gate.wait(timeout: .now() + 4) }
            return try PreviewDecoder.decode(url: url, maxPixelSize: edge)
        }
        let single = SinglePhotoViewController(session: session, pipeline: pipe)
        let w = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 900, height: 600),
                         styleMask: .titled, backing: .buffered, defer: false)
        w.contentViewController = single
        w.setContentSize(NSSize(width: 900, height: 600))
        w.orderFront(nil)
        w.layoutIfNeeded()
        single.setThumbnailsAllowed(true)
        defer { gate.signal(); single.setThumbnailsAllowed(false); w.orderOut(nil) }
        single.showSelection()
        XCTAssertTrue(spin { single.canvas.displayedURL == first })
        scroll(single.canvas, .began, -290, time: 1)
        let page = single.pager.neighborForTesting.1
        XCTAssertNil(page.contents)
        gate.signal()
        XCTAssertTrue(spin { page.contents != nil })
        XCTAssertTrue(page.contents as AnyObject? === pipe.cachedPreview(index: 1)?.image)
        XCTAssertEqual(session.currentURL, first)
        XCTAssertEqual(single.pager.offset, -290)
        scroll(single.canvas, .changed, 400, time: 2)
        single.pager.upgrade(try XCTUnwrap(session.item(at: 1)), image: try XCTUnwrap(pipe.cachedPreview(index: 1)).image)
        XCTAssertNil(page.contents, "换方向后迟到的像素不得落到另一侧")
        scroll(single.canvas, .cancelled, 0, time: 2.1)
    }
}

extension GridPinchTests {
    @MainActor
    func testDoubleTapDuringPinchLandingFollowsTheVisiblePhotoNotItsNewRow() throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        let b = try wall()
        let window = try XCTUnwrap(b.window)
        defer { window.orderOut(nil) }
        let grid = b.gridController, cv = grid.collection
        grid.setZoom(.nine)
        _ = cv.onClick?(20, [])
        let selected = try XCTUnwrap(b.session.item(at: 20))
        XCTAssertTrue(spin { grid.thumbnail(at: 20) != nil })
        send(b, .began, 2.5)
        send(b, .ended)
        let anchor = try XCTUnwrap(cv.item(at: IndexPath(item: 20, section: 0)) as? MediaGridItem)
        let box = try XCTUnwrap(anchor.displayedPhotoArea(in: cv))
        let under = CGPoint(x: box.midX, y: box.midY)
        XCTAssertNotEqual(cv.indexPathForItem(at: under)?.item, 20)
        XCTAssertEqual(cv.photoHitTest?(under), 20)
        let opening = try XCTUnwrap(grid.transitionSource(at: 20, in: cv))
        XCTAssertEqual(opening.frame.midX, under.x, accuracy: 1)
        XCTAssertEqual(opening.frame.midY, under.y, accuracy: 1)
        let point = cv.convert(under, to: nil)
        func click(_ count: Int) throws {
            for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: count, clickCount: count, pressure: 1))
                // The XCTest host is not necessarily the foreground application.
                // Exercise both halves of the normal dispatch without having
                // AppKit consume a synthetic first click to activate the host.
                XCTAssertFalse(b.routeInput(event))
                if kind == .leftMouseDown {
                    cv.mouseDown(with: event)
                    if count == 1 { XCTAssertTrue(cv.isTrackingGesture) }
                } else { cv.mouseUp(with: event) }
            }
        }
        try click(1)
        XCTAssertEqual(b.session.current, selected)
        XCTAssertTrue(grid.pinch.isSettling)
        XCTAssertTrue(spin { !grid.pinch.isSettling })
        try click(2)
        XCTAssertTrue(b.singleControllerIsVisible)
        XCTAssertEqual(b.session.current, selected)
        XCTAssertTrue(spin(seconds: 2) { b.canvas.displayedURL == selected.url })
        XCTAssertEqual(b.deletionTargets, [selected.url])
    }

    @MainActor
    func testDocumentScrollAloneCannotBeginAFileDrag() throws {
        let b = try wall()
        let w = try XCTUnwrap(b.window)
        defer { w.orderOut(nil) }
        let grid = b.gridController, cv = grid.collection
        let photo = try XCTUnwrap(grid.transitionSource(at: 3, in: cv))
        let click = cv.convert(CGPoint(x: photo.frame.midX, y: photo.frame.midY), to: nil)
        func mouse(_ type: NSEvent.EventType, dx: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: click.x + dx, y: click.y),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: w.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        var drags = 0
        cv.startFileDrag = { _,_,_,_ in drags += 1 }
        cv.mouseDown(with: try mouse(.leftMouseDown, dx: 0))
        grid.scrollToOffsetForTesting(200)
        cv.mouseDragged(with: try mouse(.leftMouseDragged, dx: 1))
        XCTAssertEqual(drags, 0)
        cv.mouseDragged(with: try mouse(.leftMouseDragged, dx: 12))
        XCTAssertEqual(drags, 1)
        XCTAssertEqual(b.session.selection, [3])
    }
}

extension GridPinchTests {
    @MainActor
    func testSmallChangesKeepTheTierAndModerateChangesStopAtSevenOrFive() throws {
        let b = try wall()
        defer { b.window?.orderOut(nil) }
        let grid = b.gridController
        let reloads = grid.fullReloadCountForTesting
        for sign: CGFloat in [-1, 1] {
            send(b, .began, 0.19 * sign)
            XCTAssertEqual(grid.pinch.gesture?.target, .five)
            send(b, .ended)
            XCTAssertEqual(grid.zoom, .five)
            XCTAssertEqual(grid.fullReloadCountForTesting, reloads)
            XCTAssertTrue(spin { !grid.pinch.isSettling })
        }
        send(b, .began, -0.42)
        for i in 0..<40 {
            send(b, .changed, i.isMultiple(of: 2) ? 0.012 : -0.012)
            XCTAssertEqual(grid.pinch.gesture?.target, .seven)
        }
        send(b, .ended)
        XCTAssertEqual(grid.zoom, .seven)
        send(b, .began, 0.48)
        send(b, .ended)
        XCTAssertEqual(grid.zoom, .five)
        XCTAssertEqual(grid.fullReloadCountForTesting, reloads + 2)
        b.zoomIn()
        XCTAssertEqual(grid.zoom, .three)
        XCTAssertFalse(grid.pinch.isSettling)
        b.zoomOut()
        XCTAssertEqual(grid.zoom, .five)
    }
}

extension GridPinchTests {
    @MainActor
    func testFirstScrollAfterReflowHasNoGapsOrOldPreparedRows() throws {
        let b = try wall()
        defer { b.window?.orderOut(nil) }
        let grid = b.gridController, cv = grid.collection
        let scroll = try XCTUnwrap(cv.enclosingScrollView)
        let clip = scroll.contentView
        let layout = try XCTUnwrap(cv.collectionViewLayout as? GridLayout)
        grid.setZoom(.nine)
        grid.revealItem(at: 66)
        b.session.select(index: 66)
        let sequence = b.session.items
        for amount: CGFloat in [2.5, -0.94, 0.38, 0.50, -0.45] {
            let count = grid.fullReloadCountForTesting
            send(b, .began, amount)
            send(b, .ended)
            XCTAssertEqual(grid.fullReloadCountForTesting, count + 1)
            for distance: CGFloat in [0, 0.84, -0.42] {
                let bounds = clip.bounds
                if distance != 0 {
                    clip.scroll(to: clip.constrainBoundsRect(bounds.offsetBy(dx: 0, dy: bounds.height * distance)).origin)
                    scroll.reflectScrolledClipView(clip)
                }
                b.window?.layoutIfNeeded()
                cv.layoutSubtreeIfNeeded()
                let viewport = BrowserTransitionSource.viewport(of: scroll, in: cv)
                let rows = layout.layoutAttributesForElements(in: viewport).compactMap { $0.indexPath?.item }
                XCTAssertFalse(rows.isEmpty)
                for row in rows {
                    let cell = try XCTUnwrap(cv.item(at: IndexPath(item: row, section: 0)) as? MediaGridItem)
                    XCTAssertEqual(cell.representedURL, sequence[row].url)
                    XCTAssertEqual(cell.view.frame.width, layout.photoArea, accuracy: 1)
                    XCTAssertEqual(cell.view.frame.minY, layout.photoAreaFrame(at: row).minY, accuracy: 1)
                    XCTAssertFalse(cell.view.isHiddenOrHasHiddenAncestor)
                    if distance != 0 {
                        XCTAssertTrue(CATransform3DIsIdentity(try XCTUnwrap(cell.view.layer?.sublayerTransform)))
                    }
                }
                XCTAssertEqual(b.session.selection, [66])
                XCTAssertEqual(b.session.items, sequence)
            }
        }
    }
}

extension HistoryGestureTests {
    @MainActor
    func testSuccessfulNativeLiftDoesNotWaitForSlowSettleOrConsumeHistoryTwice() throws {
        let (b, tracker, e) = try setupWindow()
        defer { b.window?.orderOut(nil) }
        let child = library.appendingPathComponent("folder.jpg", isDirectory: true)
        b.open(child)
        XCTAssertTrue(spin { !b.scanning })
        XCTAssertTrue(b.routeInput(e))
        tracker.call(0.17, .began)
        tracker.call(0.665, .ended)
        XCTAssertEqual(b.session.directory?.path, child.path, "不要在 AppKit 跟踪回调中同步替换文档")
        XCTAssertTrue(spin(seconds: 0.4) { b.session.directory?.path == self.library.path })
        XCTAssertTrue(tracker.call(1, [], done: true))
        XCTAssertEqual(b.session.directory?.path, library.path)
        XCTAssertTrue(spin { !b.scanning })
        e.x = -21
        XCTAssertTrue(b.routeInput(e))
        tracker.call(-0.7, .ended)
        b.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
        RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        XCTAssertTrue(tracker.call(-1, [], done: true))
        XCTAssertEqual(b.session.directory?.path, library.path)
    }
}

extension GridPinchTests {
    @MainActor
    func testLowerRightRecentSelectionStaysVisibleDuringTheWholePinch() throws {
        let b = try wall()
        defer { b.window?.orderOut(nil) }
        let grid = b.gridController, cv = grid.collection
        grid.setZoom(.nine)
        let layout = try XCTUnwrap(cv.collectionViewLayout as? GridLayout)
        let scroll = try XCTUnwrap(cv.enclosingScrollView)
        let clip = scroll.contentView
        let viewport = BrowserTransitionSource.viewport(of: scroll, in: cv)
        let firstBounds = clip.bounds
        let last = try XCTUnwrap(grid.visibleIndexes.last { row in
            guard row % 9 == 8 else { return false }
            let path = IndexPath(item: row, section: 0)
            return layout.layoutAttributesForItem(at: path).map { viewport.contains($0.frame) } == true
        })
        _ = cv.onClick?(0, [])
        _ = cv.onClick?(last, .command)
        let tile = try XCTUnwrap(cv.item(at: IndexPath(item: last, section: 0)) as? MediaGridItem)
        XCTAssertTrue(spin { grid.thumbnail(at: last) != nil && !grid.hasActiveZoomTransitionForTesting })
        let original = try XCTUnwrap(tile.displayedPhotoArea(in: cv))
        send(b, .began)
        for i in 0..<24 {
            send(b, .changed, i < 12 ? 0.06 : -0.06)
            XCTAssertEqual(clip.bounds, firstBounds)
            let area = try XCTUnwrap(tile.displayedPhotoArea(in: cv))
            XCTAssertTrue(viewport.insetBy(dx: -1, dy: -1).contains(area), "中途不能将最近选中的照片推出右侧或底部")
            if i == 11 {
                XCTAssertGreaterThan(original.maxY * grid.pinch.scale, viewport.maxY, "此夹具必须覆盖未约束时会离屏的情形")
                RunLoop.main.run(until: Date().addingTimeInterval(0.06))
                let shown = try XCTUnwrap(cv.layer?.presentation()?.sublayerTransform)
                let root = try XCTUnwrap(cv.layer)
                let x = root.bounds.minX + root.bounds.width * root.anchorPoint.x
                let y = root.bounds.minY + root.bounds.height * root.anchorPoint.y
                let displayed = original.offsetBy(dx: -x, dy: -y)
                    .applying(CATransform3DGetAffineTransform(shown)).offsetBy(dx: x, dy: y)
                XCTAssertEqual(displayed.minX, area.minX, accuracy: 1)
                XCTAssertEqual(displayed.maxY, area.maxY, accuracy: 1)
                XCTAssertTrue(viewport.insetBy(dx: -1, dy: -1).contains(displayed))
            }
        }
        send(b, .ended)
        XCTAssertEqual(grid.zoom, .nine)
        XCTAssertEqual(b.session.selection, IndexSet([0,last]))
        XCTAssertEqual(clip.bounds, firstBounds)
    }
}

extension GridPinchTests {
    @MainActor
    func testReselectingTheSameGroupInANewOrderChangesThePinchAnchor() throws {
        let b = try wall()
        defer { b.window?.orderOut(nil) }
        let grid = b.gridController, cv = grid.collection
        let clip = try XCTUnwrap(cv.enclosingScrollView?.contentView)
        grid.setZoom(.nine)
        _ = cv.onClick?(0, [])
        _ = cv.onClick?(20, .command)
        send(b, .began, 2.5)
        XCTAssertEqual(grid.pinch.anchorIndex, 20)
        send(b, .ended)
        XCTAssertGreaterThan(clip.bounds.minY, -clip.contentInsets.top + 100)
        send(b, .began, -0.94)
        send(b, .ended)
        XCTAssertTrue(spin { !grid.pinch.isSettling })
        XCTAssertEqual(clip.bounds.minY, -clip.contentInsets.top, accuracy: 1)
        _ = cv.onClick?(0, .command)
        _ = cv.onClick?(0, .command)
        XCTAssertEqual(b.session.selection, [0,20])
        send(b, .began, 2.5)
        XCTAssertEqual(grid.pinch.anchorIndex, 0, "同组选片的最近项变了，不能按相同 IndexSet 沿用旧锚点")
        send(b, .ended)
        XCTAssertEqual(clip.bounds.minY, -clip.contentInsets.top, accuracy: 1)
        XCTAssertTrue(grid.visibleIndexes.contains(0))
        XCTAssertEqual(b.session.selection, [0,20])
    }
}

extension GridPinchTests {
    @MainActor
    func testPreviewAddsCachedRowsWithoutReloadOrVisibleOldCells() throws {
        let b = try wall()
        defer { b.window?.orderOut(nil) }
        let g = b.gridController, cv = g.collection
        let clip = try XCTUnwrap(cv.enclosingScrollView?.contentView)
        let start = clip.bounds
        g.setStyle(.square)
        g.setShowsFilenames(true)
        b.session.setSelection([])
        let order = b.session.items
        let reloads = g.fullReloadCountForTesting
        let current = Set(cv.visibleItems().map(ObjectIdentifier.init))
        let demand = g.thumbnails.wantedIndicesForTesting
        send(b, .began)
        for _ in 0..<20 { send(b, .changed, -0.021) }
        let plane = try XCTUnwrap(g.pinch.preview)
        XCTAssertEqual(plane.arrangement, .seven)
        XCTAssertTrue(spin { plane.isReady && cv.layer?.presentation()?.opacity == 0 })
        let size = try XCTUnwrap(plane.displayedFrame(at: 2)).width
        XCTAssertEqual(size, GridZoom.five.photoArea(in: clip.bounds.width) * g.pinch.scale, accuracy: 1)
        XCTAssertFalse(plane.layer.isHidden)
        XCTAssertEqual(cv.layer?.opacity, 0)
        XCTAssertEqual(g.thumbnails.wantedIndicesForTesting, demand)
        XCTAssertEqual(clip.bounds, start)
        XCTAssertEqual(g.fullReloadCountForTesting, reloads)
        XCTAssertEqual(Set(cv.visibleItems().map(ObjectIdentifier.init)), current)
        send(b, .changed, -0.40)
        XCTAssertEqual(plane.arrangement, .nine)
        XCTAssertTrue(g.pinch.preview === plane)
        RunLoop.main.run(until: Date().addingTimeInterval(0.055))
        let shown = try XCTUnwrap(plane.layer.presentation()?.sublayers)
        XCTAssertGreaterThan(shown.count, current.count)
        XCTAssertTrue(shown.contains { $0.sublayers?.first?.sublayers?.first?.contents != nil })
        let visible = shown.map(\.frame).filter { $0.intersects(plane.layer.bounds) }
        for (i, frame) in visible.enumerated() {
            XCTAssertFalse(visible.prefix(i).contains { $0.intersects(frame) })
        }
        let frozen = shown.map(\.frame)
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertEqual(plane.layer.presentation()?.sublayers?.map(\.frame), frozen)
        send(b, .changed, 0.34)
        XCTAssertEqual(plane.arrangement, .seven)
        let held = try XCTUnwrap(plane.displayedFrame(at: 2))
        send(b, .ended)
        XCTAssertEqual(g.zoom, .seven)
        XCTAssertEqual(g.fullReloadCountForTesting, reloads + 1)
        XCTAssertNil(plane.layer.superlayer)
        XCTAssertEqual(cv.layer?.opacity, 1)
        let cell = try XCTUnwrap(cv.item(at: IndexPath(item: 2, section: 0)) as? MediaGridItem)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let landing = try XCTUnwrap(cell.displayedPhotoArea(in: g.view))
            XCTAssertEqual(landing.width, held.width, accuracy: 1)
            XCTAssertEqual(landing.midX, held.midX, accuracy: 1)
            XCTAssertEqual(landing.midY, held.midY, accuracy: 1)
        }
        XCTAssertTrue(spin { !g.pinch.isSettling })
        XCTAssertEqual(b.session.items, order)
        XCTAssertEqual(clip.bounds, start)
        XCTAssertTrue(b.session.selection.isEmpty)
    }

    @MainActor
    func testCrossingWrapKeepsOneContinuousSelectionUntilLiftAndRestoresOnInterruption() throws {
        let b = try wall()
        defer { b.window?.orderOut(nil) }
        let g = b.gridController, cv = g.collection
        let path = IndexPath(item: 7, section: 0)
        _ = cv.onClick?(1, [])
        _ = cv.onClick?(7, .command)
        let selected = try XCTUnwrap(cv.item(at: path) as? MediaGridItem)
        let original = try XCTUnwrap(selected.displayedPhotoArea(in: g.view))
        let scroll = try XCTUnwrap(cv.enclosingScrollView)
        let viewport = BrowserTransitionSource.viewport(of: scroll, in: g.view)
        let offset = scroll.contentView.bounds
        let reloads = g.fullReloadCountForTesting
        send(b, .began, -0.11)
        let plane = try XCTUnwrap(g.pinch.preview)
        for i in 0..<78 {
            send(b, .changed, i < 61 ? -0.012 : 0.012)
            let held = try XCTUnwrap(plane.displayedFrame(at: 7))
            XCTAssertEqual(held.midX, original.midX, accuracy: 1)
            XCTAssertTrue(viewport.insetBy(dx: -1, dy: -1).contains(held))
            XCTAssertEqual(scroll.contentView.bounds, offset)
            XCTAssertEqual(b.session.selection, [1, 7])
            if i == 60 { XCTAssertEqual(g.pinch.gesture?.target, .nine) }
        }
        XCTAssertEqual(g.fullReloadCountForTesting, reloads)
        b.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
        send(b, .ended)
        XCTAssertNil(plane.layer.superlayer)
        XCTAssertEqual(cv.layer?.opacity, 1)
        XCTAssertEqual(g.zoom, .five)
        XCTAssertEqual(selected.displayedPhotoArea(in: g.view), original)
        XCTAssertEqual(b.session.selection, [1, 7])
    }

    @MainActor
    func testCatchingAReboundContinuesInTheDirectionOfTheNewFingers() throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        let b = try wall()
        defer { b.window?.orderOut(nil) }
        let g = b.gridController
        send(b, .began, 0.51)
        send(b, .ended)
        let value = g.pinch.scale
        XCTAssertGreaterThan(value, 1.30)
        send(b, .began)
        XCTAssertEqual(g.pinch.scale, value, accuracy: 0.001)
        send(b, .changed, 0.02)
        XCTAssertGreaterThan(g.pinch.scale, value)
        send(b, .changed, -0.04)
        XCTAssertLessThan(g.pinch.scale, value)
        send(b, .cancelled)
        XCTAssertTrue(spin { !g.pinch.isSettling })
        XCTAssertEqual(g.zoom, .five)
        XCTAssertNil(g.pinch.preview)
        XCTAssertEqual(g.collection.layer?.opacity, 1)
    }
}

extension GridPinchTests {
    /// Study 044 is the 50th entry in the practice folder, with six items
    /// before the numbered stills. It wraps from centre to right to left.
    @MainActor
    func testStudy44RefillsAllIntermediateRowsWhileHeldAndGlidesOnLift() throws {
        let b = try wall()
        defer { b.window?.orderOut(nil) }
        let grid = b.gridController, cv = grid.collection, index = 49
        let scroll = try XCTUnwrap(cv.enclosingScrollView)
        let clip = scroll.contentView
        let layout = try XCTUnwrap(cv.collectionViewLayout as? GridLayout)
        grid.setStyle(.square)
        grid.setZoom(.three)
        XCTAssertTrue(spin { !grid.hasActiveZoomTransitionForTesting })
        grid.scrollToOffsetForTesting(layout.photoAreaFrame(at: index).midY - (clip.bounds.height + clip.contentInsets.top) / 2)
        _ = cv.onClick?(index, [])
        XCTAssertTrue(spin { grid.thumbnail(at: index) != nil })
        let start = clip.bounds
        let count = grid.fullReloadCountForTesting
        let sequence = b.session.items
        let source = try XCTUnwrap(grid.transitionSource(at: index, in: grid.view))
        let point = grid.view.convert(CGPoint(x: source.frame.midX, y: source.frame.midY), to: nil)
        let e = SampleGesture()
        e.kind = .magnify
        e.point = point
        func update(_ phase: NSEvent.Phase, _ amount: CGFloat = 0) {
            e.stagePhase = phase
            e.scale = amount
            b.window?.sendEvent(e)
        }
        func hold(_ tier: GridZoom) throws -> CGRect {
            let plane = try XCTUnwrap(grid.pinch.preview)
            XCTAssertEqual(grid.pinch.gesture?.target, tier)
            XCTAssertEqual(plane.arrangement, tier, "目标档位和手指下的实际排布要同时改变")
            let center = try XCTUnwrap(plane.displayedFrame(at: index))
            let n = tier.columns
            let row = try (index - n/2 ... index + n/2).map { try XCTUnwrap(plane.displayedFrame(at: $0)) }
            let above = try XCTUnwrap(plane.displayedFrame(at: index - n))
            let below = try XCTUnwrap(plane.displayedFrame(at: index + n))
            XCTAssertEqual(center.midX, source.frame.midX, accuracy: 1)
            XCTAssertEqual(above.midX, center.midX, accuracy: 1)
            XCTAssertEqual(below.midX, center.midX, accuracy: 1)
            XCTAssertGreaterThan(above.midY, center.midY)
            XCTAssertLessThan(below.midY, center.midY)
            for (a, b) in zip(row, row.dropFirst()) {
                XCTAssertEqual(a.midY, b.midY, accuracy: 1)
                XCTAssertLessThan(a.maxX, b.minX)
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.065))
            let layers = try XCTUnwrap(plane.layer.presentation()?.sublayers)
            let visibleRow = layers.filter { abs($0.frame.midY + plane.layer.frame.minY - center.midY) < 1 }
            XCTAssertEqual(visibleRow.count, n)
            XCTAssertEqual(cv.layer?.presentation()?.opacity, 0)
            XCTAssertEqual(grid.fullReloadCountForTesting, count)
            XCTAssertEqual(grid.zoom, .three)
            XCTAssertEqual(clip.bounds, start)
            XCTAssertEqual(b.session.selection, [index])
            XCTAssertEqual(b.session.items, sequence)
            return center
        }
        update(.began)
        update(.changed, -0.53)
        _ = try hold(.five)
        update(.changed, -0.23)
        _ = try hold(.seven)
        update(.changed, -0.15)
        _ = try hold(.nine)
        update(.changed, 0.17)
        let held = try hold(.seven)
        update(.ended)
        XCTAssertEqual(grid.zoom, .seven)
        XCTAssertEqual(grid.fullReloadCountForTesting, count + 1)
        let cell = try XCTUnwrap(cv.item(at: IndexPath(item: index, section: 0)) as? MediaGridItem)
        let end = grid.view.convert(layout.photoAreaFrame(at: index), from: cv)
        XCTAssertGreaterThan(held.midX - end.midX, 100)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let handoff = try XCTUnwrap(cell.displayedPhotoArea(in: grid.view))
            XCTAssertEqual(handoff.midX, held.midX, accuracy: 1)
            XCTAssertEqual(handoff.midY, held.midY, accuracy: 1)
            XCTAssertTrue(spin {
                guard let box = cell.displayedPhotoArea(in: grid.view) else { return false }
                return box.midX > end.midX + 5 && box.midX < held.midX - 5
            })
        }
        XCTAssertTrue(spin { !grid.pinch.isSettling })
        XCTAssertEqual(try XCTUnwrap(cell.displayedPhotoArea(in: grid.view)).midX, end.midX, accuracy: 1)
        XCTAssertEqual(b.session.selection, [index])
    }

    @MainActor
    func testNineAcrossShowsSevenThenFiveBeforeAReachableThirdStep() throws {
        let b = try wall()
        defer { b.window?.orderOut(nil) }
        let grid = b.gridController, cv = grid.collection
        let clip = try XCTUnwrap(cv.enclosingScrollView?.contentView)
        grid.setZoom(.nine)
        XCTAssertTrue(spin { !grid.hasActiveZoomTransitionForTesting })
        let layout = try XCTUnwrap(cv.collectionViewLayout as? GridLayout)
        grid.scrollToOffsetForTesting(layout.photoAreaFrame(at: 49).midY - (clip.bounds.height + clip.contentInsets.top) / 2)
        _ = cv.onClick?(49, [])
        let bounds = clip.bounds
        let count = grid.fullReloadCountForTesting
        send(b, .began)
        for (step, tier) in [(0.38, GridZoom.seven), (0.53, .five), (0.57, .three),
                             (-0.50, .five), (-0.61, .seven)] {
            for _ in 0..<20 { send(b, .changed, CGFloat(step) / 20) }
            let plane = try XCTUnwrap(grid.pinch.preview)
            XCTAssertEqual(grid.pinch.gesture?.target, tier)
            XCTAssertEqual(plane.arrangement, tier)
            let frame = try XCTUnwrap(plane.displayedFrame(at: 49))
            let nextRow = try XCTUnwrap(plane.displayedFrame(at: 49 + tier.columns))
            XCTAssertEqual(frame.midX, nextRow.midX, accuracy: 1)
            XCTAssertEqual(clip.bounds, bounds)
            XCTAssertEqual(grid.zoom, .nine)
            XCTAssertEqual(grid.fullReloadCountForTesting, count)
        }
        send(b, .cancelled)
        XCTAssertTrue(spin { !grid.pinch.isSettling })
        XCTAssertEqual(clip.bounds, bounds)
        XCTAssertEqual(grid.zoom, .nine)
        XCTAssertNil(grid.pinch.preview)
        XCTAssertEqual(cv.layer?.opacity, 1)
        XCTAssertEqual(grid.fullReloadCountForTesting, count)
    }
}

extension GridPinchTests {
    @MainActor
    func testPointer59ChangesNeighboursWithoutChangingSelectionOrDocumentAnchor() throws {
        let b = try wall()
        defer { b.window?.orderOut(nil) }
        let grid = b.gridController, cv = grid.collection
        let scroll = try XCTUnwrap(cv.enclosingScrollView), clip = scroll.contentView
        let layout = try XCTUnwrap(cv.collectionViewLayout as? GridLayout)
        grid.setZoom(.nine)
        XCTAssertTrue(spin { !grid.hasActiveZoomTransitionForTesting })
        b.session.select(index: 0)
        let focus = layout.photoAreaFrame(at: 58)
        grid.scrollToOffsetForTesting(focus.midY - (clip.bounds.height + clip.contentInsets.top) / 2)
        let top = try XCTUnwrap(grid.visibleIndexes.first)
        XCTAssertFalse(grid.visibleIndexes.contains(0))
        let start = clip.bounds
        let e = SampleGesture()
        e.kind = .magnify
        e.point = cv.convert(CGPoint(x: focus.midX, y: focus.midY), to: nil)
        b.window?.sendEvent(e)
        e.stagePhase = .changed
        for (change, tier) in [(0.36, GridZoom.seven), (0.57, .five), (0.55, .three), (-0.55, .five)] {
            e.scale = CGFloat(change)
            b.window?.sendEvent(e)
            let preview = try XCTUnwrap(grid.pinch.preview)
            XCTAssertEqual(preview.arrangement, tier)
            let held = try XCTUnwrap(preview.displayedFrame(at: 58))
            for offset in -(tier.columns/2)...(tier.columns/2) {
                let neighbour = try XCTUnwrap(preview.displayedFrame(at: 58 + offset))
                XCTAssertEqual(neighbour.midY, held.midY, accuracy: 1)
            }
            XCTAssertEqual(try XCTUnwrap(preview.displayedFrame(at: 58 + tier.columns)).midX, held.midX, accuracy: 1)
            XCTAssertEqual(b.session.selection, [0])
            XCTAssertEqual(clip.bounds, start)
            e.point.x += 8
        }
        e.scale = 0
        e.stagePhase = .ended
        b.window?.sendEvent(e)
        XCTAssertEqual(grid.zoom, .five)
        XCTAssertEqual(b.session.selection, [0])
        XCTAssertTrue(grid.visibleIndexes.contains(top))
        XCTAssertFalse(grid.visibleIndexes.contains(0))
    }
}

extension GridPinchTests {
    @MainActor
    func testLiveSevenColumnsDoNotFillThePartialLastRowOrCutTheFirstColumnAway() throws {
        let b = try wall()
        defer { b.window?.orderOut(nil) }
        let g = b.gridController, cv = g.collection
        g.setZoom(.three)
        XCTAssertTrue(spin { !g.hasActiveZoomTransitionForTesting })
        g.scrollToOffsetForTesting(.greatestFiniteMagnitude)
        _ = cv.onClick?(160, [])
        let scroll = try XCTUnwrap(cv.enclosingScrollView)
        let viewport = BrowserTransitionSource.viewport(of: scroll, in: g.view)
        let offset = scroll.contentView.bounds
        send(b, .began, -0.765)
        let plane = try XCTUnwrap(g.pinch.preview)
        XCTAssertEqual(plane.arrangement, .seven)
        let frame = try XCTUnwrap(plane.displayedFrame(at: 160))
        let first = try XCTUnwrap(plane.displayedFrame(at: 154))
        XCTAssertEqual(frame.midY, first.midY, accuracy: 0.5)
        XCTAssertTrue(first.intersects(viewport))
        XCTAssertTrue(viewport.insetBy(dx: -1, dy: -1).contains(frame))
        for i in 161...164 {
            let last = try XCTUnwrap(plane.displayedFrame(at: i))
            XCTAssertLessThan(last.midY, frame.midY)
            XCTAssertEqual(last.midX, try XCTUnwrap(plane.displayedFrame(at: i - 7)).midX, accuracy: 1)
        }
        XCTAssertNil(plane.displayedFrame(at: 165))
        XCTAssertEqual(scroll.contentView.bounds, offset)
        send(b, .ended)
        XCTAssertTrue(spin { !g.pinch.isSettling })
        XCTAssertEqual(g.zoom, .seven)
        XCTAssertEqual(cv.numberOfItems(inSection: 0), 165)
        XCTAssertEqual(b.session.selection, [160])
    }
}

extension GridPinchTests {
    @MainActor
    func testZoomDoesNotCoverPhotosOrReplaceTheStatusWithAColumnCount() throws {
        let b = try wall()
        defer { b.window?.orderOut(nil) }
        let grid = b.gridController
        let host = try XCTUnwrap(grid.view.layer)
        let status = b.statusTextForTesting
        // The actual preview layer is the only additional surface needed.
        let original = Set((host.sublayers ?? []).map(ObjectIdentifier.init))
        send(b, .began, -0.09)
        send(b, .changed, -0.33)
        let plane = try XCTUnwrap(grid.pinch.preview)
        XCTAssertEqual(plane.arrangement, .seven)
        XCTAssertFalse(plane.layer.isHidden)
        RunLoop.main.run(until: Date().addingTimeInterval(0.06))
        let added = host.sublayers?.filter { !original.contains(ObjectIdentifier($0)) } ?? []
        XCTAssertEqual(added, [plane.layer], "照片上方不再显示每行张数")
        send(b, .ended)
        XCTAssertEqual(grid.zoom, .seven)
        XCTAssertEqual(b.statusTextForTesting, status)
        b.zoomOut()
        XCTAssertEqual(grid.zoom, .nine)
        XCTAssertEqual(b.statusTextForTesting, status)
        b.zoomIn()
        XCTAssertEqual(grid.zoom, .seven)
        XCTAssertEqual(b.statusTextForTesting, status)
        b.fitToWindow()
        XCTAssertEqual(grid.zoom, .five)
        XCTAssertEqual(b.statusTextForTesting, status)
    }
}

extension GridPinchTests {
    @MainActor
    func testOnlyChangingSlotsDissolveAndReverseWhileTheFocusTracksTheFingers() throws {
        let b = try wall()
        defer { b.window?.orderOut(nil) }
        let g = b.gridController, cv = g.collection
        let clip = try XCTUnwrap(cv.enclosingScrollView?.contentView)
        g.setShowsFilenames(true)
        _ = cv.onClick?(7, [])
        let start = clip.bounds, reloads = g.fullReloadCountForTesting
        let order = b.session.items
        send(b, .began, -0.11)
        let plane = try XCTUnwrap(g.pinch.preview)
        XCTAssertTrue(spin { plane.isReady && cv.layer?.presentation()?.opacity == 0 })
        func slot(_ item: Int) throws -> CALayer {
            let frame = try XCTUnwrap(plane.displayedFrame(at: item))
            return try XCTUnwrap(plane.layer.sublayers?.first { layer in
                abs(layer.frame.midX + plane.layer.frame.minX - frame.midX) < 1 &&
                abs(layer.frame.midY + plane.layer.frame.minY - frame.midY) < 1
            })
        }
        func surface(_ box: CALayer) -> CALayer {
            guard let layers = box.sublayers, layers.count == 1, let first = layers.first else { return box }
            return first
        }
        func caption(_ box: CALayer) -> String? {
            surface(box).sublayers?.compactMap { ($0 as? CATextLayer)?.string as? String }.first
        }
        let focus = try slot(7), below = try slot(12)
        let count = plane.layer.sublayers?.count
        let startWidth = focus.frame.width
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        send(b, .changed, -0.31)
        XCTAssertEqual(plane.arrangement, .seven)
        let replacement = try slot(14)
        XCTAssertEqual(caption(replacement), order[14].name)
        if !reduced {
            XCTAssertTrue(replacement === below, "正下方的格子要原地换内容")
            let transition = try XCTUnwrap(surface(replacement).animation(forKey: kCATransition) as? CATransition)
            XCTAssertEqual(transition.type, .fade)
            let entering = try slot(10)
            XCTAssertTrue(spin(seconds: 0.3) {
                guard let opacity = entering.presentation()?.opacity else { return false }
                return opacity > 0.02 && opacity < 0.98
            }, "新列应实际经过半透明帧")
        } else {
            XCTAssertNil(surface(replacement).animation(forKey: kCATransition))
        }
        send(b, .changed, -0.045)
        XCTAssertTrue(try slot(7) === focus)
        XCTAssertNil(focus.animationKeys())
        XCTAssertNil(surface(focus).animationKeys())
        XCTAssertNil(plane.layer.animationKeys())
        XCTAssertLessThan(focus.frame.width, startWidth)
        XCTAssertEqual(focus.presentation()?.opacity, 1)
        // A coalesced reversal can return to 1x in one event. The real
        // wall must not cut in front of the last change of neighbours.
        send(b, .changed, 0.465)
        XCTAssertEqual(plane.arrangement, .five)
        XCTAssertFalse(plane.layer.isHidden)
        XCTAssertEqual(cv.layer?.opacity, 0)
        let restored = try slot(12)
        XCTAssertTrue(restored === below)
        XCTAssertEqual(caption(restored), order[12].name)
        XCTAssertTrue(spin {
            let slots = plane.layer.sublayers ?? []
            return slots.allSatisfy { $0.animationKeys() == nil && surface($0).animationKeys() == nil && $0.presentation()?.opacity == 1 }
        })
        let layers = try XCTUnwrap(plane.layer.presentation()?.sublayers)
        XCTAssertEqual(layers.count, count)
        XCTAssertEqual(Set(layers.compactMap(caption)).count, count, "快速反向后文件名必须一一对应")
        XCTAssertEqual(g.fullReloadCountForTesting, reloads)
        XCTAssertEqual(clip.bounds, start)
        XCTAssertEqual(b.session.selection, [7])
        send(b, .cancelled)
        XCTAssertTrue(spin { !g.pinch.isSettling })
        XCTAssertNil(plane.layer.superlayer)
        XCTAssertEqual(cv.layer?.opacity, 1)
        XCTAssertEqual(g.zoom, .five)
        XCTAssertEqual(b.session.items, order)
    }
}

extension GridPinchTests {
    @MainActor
    func testClippedColumnsFadeWithDistanceAndRestoreOnReversal() throws {
        let b = try wall()
        defer { b.window?.orderOut(nil) }
        let g = b.gridController
        g.setZoom(.nine)
        XCTAssertTrue(spin { !g.hasActiveZoomTransitionForTesting })
        _ = g.collection.onClick?(4, [])
        send(b, .began, 0.13)
        let plane = try XCTUnwrap(g.pinch.preview)
        func visibleOpacity(_ file: Int) throws -> Float {
            let box = try XCTUnwrap(plane.displayedFrame(at: file))
            let slot = try XCTUnwrap(plane.layer.presentation()?.sublayers?.first {
                abs($0.frame.midX + plane.layer.frame.minX - box.midX) < 1 &&
                abs($0.frame.midY + plane.layer.frame.minY - box.midY) < 1
            })
            return try XCTUnwrap(slot.sublayers?.first?.opacity)
        }
        send(b, .changed, 0.095)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(plane.arrangement, .nine)
        let edge = try visibleOpacity(0)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            XCTAssertGreaterThan(edge, 0)
            XCTAssertLessThan(edge, 0.92)
        } else {
            XCTAssertEqual(edge, 1)
        }
        XCTAssertEqual(try visibleOpacity(4), 1)
        XCTAssertEqual(try visibleOpacity(8), edge, accuracy: 0.03)
        send(b, .changed, -0.10)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertGreaterThan(try visibleOpacity(0), 0.97)
        XCTAssertEqual(try visibleOpacity(4), 1)
        send(b, .cancelled)
        XCTAssertTrue(spin { !g.pinch.isSettling })
        XCTAssertEqual(g.zoom, .nine)
    }

    @MainActor
    func testLiftingBeforeANewColumnFinishesFadingKeepsItsCurrentOpacity() throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        let b = try wall()
        defer { b.window?.orderOut(nil) }
        let g = b.gridController, cv = g.collection
        b.session.setSelection([])
        send(b, .began, -0.1)
        let plane = try XCTUnwrap(g.pinch.preview)
        XCTAssertTrue(spin { plane.isReady && cv.layer?.presentation()?.opacity == 0 })
        send(b, .changed, -0.32)
        let item = 6
        let box = try XCTUnwrap(plane.displayedFrame(at: item))
        let newColumn = try XCTUnwrap(plane.layer.sublayers?.first {
            abs($0.frame.midX + plane.layer.frame.minX - box.midX) < 1 &&
            abs($0.frame.midY + plane.layer.frame.minY - box.midY) < 1
        })
        var shown: Float = 1
        XCTAssertTrue(spin(seconds: 0.3) {
            shown = newColumn.presentation()?.opacity ?? 1
            return shown > 0.05 && shown < 0.8
        })
        send(b, .ended)
        XCTAssertTrue(g.pinch.isSettling)
        XCTAssertNil(plane.layer.superlayer)
        XCTAssertEqual(g.zoom, .seven)
        let tile = try XCTUnwrap(cv.item(at: IndexPath(item: item, section: 0))?.view.layer)
        XCTAssertEqual(tile.opacity, shown, accuracy: 0.2)
        XCTAssertLessThan(tile.opacity, 0.98, "正式格子不能一帧突然全亮")
        XCTAssertTrue(spin { !g.pinch.isSettling })
        XCTAssertEqual(tile.opacity, 1)
        XCTAssertTrue(b.session.selection.isEmpty)
    }
}

extension GridPinchTests {
    /// A pointer in the middle of a scrolled wall can centre a temporary row.
    /// It must never promote a file to the movable selection on finger-up.
    @MainActor
    private func checkUnselectedLift(from source: GridZoom, item: Int, by amount: CGFloat,
                                     expectAligned: Bool, offscreenSelection: Bool = false) throws {
        let b = try wall()
        defer { b.window?.orderOut(nil) }
        let g = b.gridController, cv = g.collection
        let scroll = try XCTUnwrap(cv.enclosingScrollView)
        let clip = scroll.contentView
        let layout = try XCTUnwrap(cv.collectionViewLayout as? GridLayout)
        g.setStyle(.fit)
        g.setShowsFilenames(true)
        g.setZoom(source)
        XCTAssertTrue(spin { !g.hasActiveZoomTransitionForTesting })
        b.session.setSelection(offscreenSelection ? [0] : [])
        let focus = layout.photoAreaFrame(at: item)
        let offset = focus.midY - clip.contentInsets.top - (clip.bounds.height - clip.contentInsets.top) * 0.56
        g.scrollToOffsetForTesting(offset)
        XCTAssertTrue(spin { g.thumbnail(at: item) != nil })
        let top = try XCTUnwrap(g.visibleIndexes.first)
        XCTAssertGreaterThan(top, 0)
        let before = clip.bounds
        let selected = b.session.selection
        let order = b.session.items
        let reloads = g.fullReloadCountForTesting
        let event = SampleGesture()
        event.kind = .magnify
        event.point = cv.convert(CGPoint(x: focus.midX, y: focus.midY), to: nil)
        func update(_ phase: NSEvent.Phase, _ delta: CGFloat = 0) {
            event.stagePhase = phase
            event.scale = delta
            b.window?.sendEvent(event)
        }
        update(.began)
        for _ in 0..<16 { update(.changed, amount / 16) }
        let preview = try XCTUnwrap(g.pinch.preview)
        XCTAssertEqual(preview.arrangement, .nine)
        XCTAssertEqual(preview.matchesDocumentRows, expectAligned)
        XCTAssertTrue(spin { preview.isReady && cv.layer?.presentation()?.opacity == 0 })
        let held = try XCTUnwrap(preview.displayedFrame(at: item))
        XCTAssertEqual(clip.bounds, before)
        XCTAssertEqual(g.fullReloadCountForTesting, reloads)
        update(.ended)
        let landing = clip.bounds
        let destination = cv.convert(layout.photoAreaFrame(at: item), to: g.view)
        XCTAssertGreaterThan(hypot(held.midX - destination.midX, held.midY - destination.midY),
                             layout.photoArea * 0.7, "必须覆盖临时位置和正式位置相隔很远的复现条件")
        XCTAssertEqual(g.zoom, .nine)
        XCTAssertEqual(g.fullReloadCountForTesting, reloads + 1)
        XCTAssertTrue(g.visibleIndexes.contains(top))
        XCTAssertNil(preview.layer.superlayer)
        XCTAssertFalse(g.hasActiveZoomTransitionForTesting)
        let cells = cv.visibleItems().compactMap { $0 as? MediaGridItem }
        XCTAssertTrue(cells.contains { $0.representedURL == order[item].url })
        var movement: CGFloat = 0, depth: CGFloat = 0, collisions = 0
        var shownMovement: CGFloat = 0, shownDepth: CGFloat = 0, frames = 0
        for _ in 0..<17 {
            XCTAssertEqual(clip.bounds, landing)
            XCTAssertEqual(b.session.selection, selected)
            var occupied: [CGRect] = []
            for cell in cells {
                let row = try XCTUnwrap(cv.indexPath(for: cell)?.item)
                XCTAssertEqual(cell.representedURL, order[row].url)
                let actual = try XCTUnwrap(cell.displayedPhotoArea(in: g.view))
                let box = cv.convert(layout.photoAreaFrame(at: row), to: g.view)
                movement = max(movement, abs(actual.midX - box.midX), abs(actual.midY - box.midY))
                if occupied.contains(where: { $0.intersects(actual) }) { collisions += 1 }
                occupied.append(actual)
                let layer = try XCTUnwrap(cell.view.layer)
                depth = max(depth, layer.zPosition)
                if let shown = layer.presentation(), shown.bounds.width > 0 {
                    let centre = CGPoint(x: shown.bounds.minX + shown.bounds.width * shown.anchorPoint.x,
                                         y: shown.bounds.minY + shown.bounds.height * shown.anchorPoint.y)
                    let point = CGPoint(x: cell.photoBounds.midX - centre.x, y: cell.photoBounds.midY - centre.y)
                    let moved = point.applying(CATransform3DGetAffineTransform(shown.sublayerTransform))
                    shownMovement = max(shownMovement, abs(moved.x - point.x), abs(moved.y - point.y))
                    shownDepth = max(shownDepth, shown.zPosition)
                    frames += 1
                }
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.018))
        }
        XCTAssertGreaterThan(frames, cells.count)
        XCTAssertLessThanOrEqual(movement, 1, "无可见选区时，松手不能带着照片穿过别的格子")
        XCTAssertLessThanOrEqual(shownMovement, 1, "显示层不能把临时预览的指针位置带回正式布局")
        XCTAssertEqual(depth, 0)
        XCTAssertEqual(shownDepth, 0)
        XCTAssertEqual(collisions, 0)
        XCTAssertTrue(spin { !g.pinch.isSettling })
        XCTAssertEqual(cv.layer?.opacity, 1)
        XCTAssertEqual(clip.bounds, landing)
        XCTAssertEqual(b.session.items, order)
    }

    @MainActor
    func testNoSelectionDoesNotLiftTheHoveredFileAcrossRows() throws {
        try checkUnselectedLift(from: .five, item: 66, by: -0.82, expectAligned: false)
    }

    @MainActor
    func testMatchingColumnsCannotPullTheWholeWallToThePointer() throws {
        try checkUnselectedLift(from: .five, item: 67, by: -0.82, expectAligned: true)
    }

    @MainActor
    func testOffscreenSelectionDoesNotLiftAnotherFileWhenThePointerIsInView() throws {
        try checkUnselectedLift(from: .seven, item: 65, by: -0.42, expectAligned: false, offscreenSelection: true)
    }
}

extension GridPinchTests {
    @MainActor
    func testEmptyWallLocalDissolveIsClippedAndCannotOutliveInputOrReuse() throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        let b = try wall()
        defer { b.window?.orderOut(nil) }
        let g = b.gridController, cv = g.collection
        let scroll = try XCTUnwrap(cv.enclosingScrollView)
        let clip = scroll.contentView
        let layout = try XCTUnwrap(cv.collectionViewLayout as? GridLayout)
        let original = b.session.items
        let point = 66
        b.session.setSelection([])
        g.setStyle(.fit)
        g.setShowsFilenames(true)
        for interrupt in ["finish", "next", "click", "scroll", "reuse", "focus"] {
            g.setZoom(.five)
            g.scrollToOffsetForTesting(layout.photoAreaFrame(at: point).midY - clip.bounds.height * 0.58)
            let focus = layout.photoAreaFrame(at: point)
            let center = cv.convert(CGPoint(x: focus.midX, y: focus.midY), to: nil)
            XCTAssertTrue(spin { !g.hasActiveZoomTransitionForTesting && g.thumbnail(at: point) != nil })
            g.magnify(phase: .began, delta: -0.10, at: center)
            let plane = try XCTUnwrap(g.pinch.preview)
            XCTAssertTrue(spin { plane.isReady && plane.layer.presentation() != nil })
            g.magnify(phase: .changed, delta: -0.72, at: center)
            RunLoop.main.run(until: Date().addingTimeInterval(0.14))
            let held = try XCTUnwrap(plane.layer.sublayers)
            let oldPictures = held.compactMap { $0.sublayers?.first?.sublayers?.first }.filter { $0.contents != nil }
            let visible = BrowserTransitionSource.viewport(of: scroll, in: g.view)
            let last = held.map { $0.frame.offsetBy(dx: plane.layer.frame.minX, dy: plane.layer.frame.minY) }
            let count = g.fullReloadCountForTesting
            g.magnify(phase: .ended, delta: 0, at: center)
            XCTAssertEqual(g.zoom, .nine)
            XCTAssertEqual(g.fullReloadCountForTesting, count + 1)
            XCTAssertNil(plane.layer.superlayer)
            let roots = cv.visibleItems().compactMap { $0.view.subviews.first { $0 is FillImageView }?.layer }
            let temporary = oldPictures.filter { photo in roots.contains { $0 === photo.superlayer } }
            XCTAssertFalse(temporary.isEmpty, "需在真实格内观察原地淡化，场景 \(interrupt)")
            for photo in temporary {
                let root = try XCTUnwrap(photo.superlayer)
                XCTAssertTrue(root.masksToBounds)
                XCTAssertTrue(root.bounds.insetBy(dx: -0.5, dy: -0.5).contains(photo.frame))
                XCTAssertLessThan(photo.opacity, 0.5)
                let image = try XCTUnwrap(photo.contents.map { $0 as! CGImage })
                XCTAssertEqual(photo.frame.width / photo.frame.height, CGFloat(image.width) / CGFloat(image.height), accuracy: 0.02)
            }
            for case let cell as MediaGridItem in cv.visibleItems() {
                XCTAssertEqual(cell.view.layer?.opacity, 1, "不能在释放时整墙压暗")
                let box = try XCTUnwrap(cell.displayedPhotoArea(in: g.view))
                if visible.insetBy(dx: 8, dy: 8).contains(box) {
                    let distance = last.map { hypot(box.midX - $0.midX, box.midY - $0.midY) }.min() ?? .infinity
                    XCTAssertLessThan(distance, box.width * 0.20, "换图前后格子应在同一位置")
                }
            }
            let finalBounds = clip.bounds
            switch interrupt {
            case "next":
                g.magnify(phase: .began, delta: 0, at: center)
                XCTAssertTrue(temporary.allSatisfy { $0.superlayer == nil })
                g.magnify(phase: .cancelled, delta: 0, at: center)
            case "click":
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: center, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: b.window!.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                XCTAssertFalse(b.routeInput(event))
                XCTAssertTrue(temporary.allSatisfy { $0.superlayer == nil })
            case "scroll":
                g.scrollToOffsetForTesting(finalBounds.minY + 32)
                XCTAssertTrue(temporary.allSatisfy { $0.superlayer == nil })
            case "reuse":
                let old = try XCTUnwrap(temporary.first)
                let view = try XCTUnwrap(cv.visibleItems().compactMap { $0.view.subviews.first { $0 is FillImageView } as? FillImageView }
                    .first { $0.layer === old.superlayer })
                let current = view.image
                view.image = nil
                XCTAssertNil(old.superlayer)
                view.image = current
            case "focus":
                b.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
                XCTAssertTrue(temporary.allSatisfy { $0.superlayer == nil })
            default:
                let old = try XCTUnwrap(temporary.first)
                XCTAssertTrue(spin(seconds: 0.25) {
                    guard let alpha = old.presentation()?.opacity else { return false }
                    return alpha > 0 && alpha < 0.46
                })
            }
            XCTAssertTrue(spin { !g.pinch.isSettling })
            XCTAssertTrue(temporary.allSatisfy { $0.superlayer == nil })
            XCTAssertTrue(b.session.selection.isEmpty)
            XCTAssertEqual(b.session.items, original)
            if interrupt != "scroll" { XCTAssertEqual(clip.bounds, finalBounds) }
        }
    }
}

extension GridPinchTests {
    /// At the bottom, 161 is column 0 of 7 but column 8 of 9. A hover on
    /// that file can't drag all eight other columns out of the viewport.
    @MainActor
    func testUnselectedLastRowRewrapsInOccupiedScreenSlots() throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        let b = try wall()
        defer { b.window?.orderOut(nil) }
        let g = b.gridController, cv = g.collection
        let clip = try XCTUnwrap(cv.enclosingScrollView?.contentView)
        let layout = try XCTUnwrap(cv.collectionViewLayout as? GridLayout)
        g.setShowsFilenames(true)
        g.setStyle(.fit)
        b.session.setSelection([])
        g.scrollToOffsetForTesting(.greatestFiniteMagnitude)
        let photo = layout.photoAreaFrame(at: 161)
        let point = cv.convert(CGPoint(x: photo.midX, y: photo.midY), to: nil)
        let start = clip.bounds
        let reloads = g.fullReloadCountForTesting
        g.magnify(phase: .began, delta: -0.12, at: point)
        let plane = try XCTUnwrap(g.pinch.preview)
        XCTAssertTrue(spin { plane.isReady && cv.layer?.presentation()?.opacity == 0 })
        var steps = [GridZoom]()
        var missed = 0, matched = 0
        let safe = plane.layer.bounds.insetBy(dx: 8, dy: 8)
        for i in 0..<112 {
            let before = plane.arrangement
            let occupied = (plane.layer.sublayers ?? []).compactMap { slot -> (CALayer, CGRect)? in
                let box = slot.frame
                return safe.contains(box) ? (slot,box) : nil
            }
            g.magnify(phase: .changed, delta: i < 70 ? -0.01 : 0.01, at: point)
            guard before != plane.arrangement else { continue }
            steps.append(plane.arrangement)
            // Leave an unambiguous margin. The same physical position is
            // occupied on both sides, regardless of which file now fills it.
            for slot in plane.layer.sublayers ?? [] where safe.contains(slot.frame) {
                let p = slot.position
                guard let prior = occupied.first(where: {
                    $0.1.insetBy(dx: $0.1.width * 0.21, dy: $0.1.height * 0.21).contains(p)
                }) else { continue }
                matched += 1
                if slot !== prior.0 || slot.animation(forKey: "pinchColumnEntry") != nil { missed += 1 }
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            let visibleSlots = try XCTUnwrap(plane.layer.presentation()?.sublayers?.filter { safe.contains($0.frame) })
            let dark = visibleSlots.filter { $0.opacity < 0.5 }
            XCTAssertLessThanOrEqual(dark.count * 2, visibleSlots.count, "已有格子不能整片退成空白")
            XCTAssertEqual(clip.bounds, start)
            XCTAssertEqual(g.fullReloadCountForTesting, reloads)
            XCTAssertTrue(b.session.selection.isEmpty)
            RunLoop.main.run(until: Date().addingTimeInterval(0.11))
        }
        XCTAssertEqual(steps, [.seven, .nine, .seven])
        XCTAssertGreaterThan(matched, 8)
        XCTAssertEqual(missed, 0, "原本有内容的位置必须直接换图，不得闪空")
        g.magnify(phase: .ended, delta: 0, at: point)
        XCTAssertTrue(spin { !g.pinch.isSettling })
        XCTAssertEqual(g.zoom, .seven)
        XCTAssertEqual(g.fullReloadCountForTesting, reloads + 1)
        XCTAssertEqual(cv.numberOfItems(inSection: 0), 165)
        XCTAssertTrue(b.session.selection.isEmpty)
        XCTAssertNil(plane.layer.superlayer)
        XCTAssertEqual(cv.layer?.opacity, 1)
    }
}
