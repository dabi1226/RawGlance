import AppKit
import XCTest
@testable import PhotoBrowser
@testable import PhotoBrowserCore

final class DetailPinchTests: WallTestCase {
    @MainActor
    private func wall() throws -> BrowserController {
        let b = BrowserController()
        let w = try XCTUnwrap(b.window)
        w.setFrame(NSRect(x: 30, y: 70, width: 1100, height: 750), display: false)
        w.makeKeyAndOrderFront(nil)
        b.open(library)
        XCTAssertTrue(spin { !b.scanning && b.gridController.thumbnail(at: 2) != nil })
        w.layoutIfNeeded()
        return b
    }

    @MainActor
    private func send(_ b: BrowserController, _ event: SampleGesture, _ phase: NSEvent.Phase, _ scale: CGFloat = 0) {
        event.kind = .magnify
        event.stagePhase = phase
        event.scale = scale
        b.window?.sendEvent(event)
    }

    @MainActor
    func testOnlyANewSpreadOnAPhotoOpensAndRestoresOriginalGroup() throws {
        let b = try wall()
        defer { b.window?.orderOut(nil) }
        let grid = b.gridController, host = b.contentHostForTesting
        let event = SampleGesture()
        grid.setStyle(.square)
        b.session.setSelection([2,3,5])
        let target = try XCTUnwrap(b.session.item(at: 3))
        XCTAssertTrue(spin { grid.transitionSource(at: 3, in: host) != nil })
        let initial = try XCTUnwrap(grid.transitionSource(at: 3, in: host))
        event.point = host.convert(CGPoint(x: initial.frame.midX, y: initial.frame.midY), to: nil)
        send(b, event, .began, 0.9)
        send(b, event, .ended)
        XCTAssertTrue(b.gridControllerIsVisible, "从五列开始的大幅张开只能调到三列")
        XCTAssertEqual(grid.zoom, .three)
        XCTAssertTrue(spin { !grid.pinch.isSettling })
        let start = try XCTUnwrap(grid.transitionSource(at: 3, in: host))
        let cell = try XCTUnwrap(grid.collection.item(at: IndexPath(item: 3, section: 0)))
        let group = b.session.selection
        let title = b.window?.title
        event.point = host.convert(CGPoint(x: start.frame.midX, y: start.frame.midY), to: nil)
        send(b, event, .began)
        send(b, event, .changed, 0.32)
        XCTAssertTrue(b.gridControllerIsVisible)
        XCTAssertEqual(b.session.selection, group)
        XCTAssertEqual(b.window?.title, title)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let live = try XCTUnwrap(b.detailTransitionForTesting)
            XCTAssertTrue(live.isInteractive)
            XCTAssertEqual(live.item, target)
            XCTAssertGreaterThan(live.current.source.frame.width, start.frame.width)
            XCTAssertLessThan(live.current.source.frame.width, host.bounds.width)
            XCTAssertEqual(cell.view.alphaValue, 0)
            RunLoop.main.run(until: Date().addingTimeInterval(0.06))
            XCTAssertEqual(live.presented.source.frame.width, live.current.source.frame.width, accuracy: 1)
            let before = live.presented.source.frame
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
            XCTAssertEqual(live.presented.source.frame, before)
            send(b, event, .changed, -0.24)
            XCTAssertLessThan(live.current.source.frame.width, before.width)
        }
        send(b, event, .ended)
        XCTAssertTrue(spin { b.detailTransitionForTesting == nil && grid.view.alphaValue == 1 })
        XCTAssertEqual(cell.view.alphaValue, 1)
        XCTAssertEqual(b.session.selection, group)
        XCTAssertEqual(grid.zoom, .three)
        send(b, event, .began, 0.49)
        send(b, event, .ended)
        XCTAssertTrue(spin { b.detailTransitionForTesting == nil })
        XCTAssertTrue(b.gridControllerIsVisible, "轻微张开不再直接进入大图")
        XCTAssertEqual(b.session.selection, group)
        send(b, event, .began, 0.80)
        let heldTransition = b.detailTransitionForTesting
        let end = b.detailTransitionForTesting?.current.source.frame
        send(b, event, .ended)
        XCTAssertTrue(b.singleControllerIsVisible)
        XCTAssertEqual(b.session.current, target)
        XCTAssertEqual(b.window?.title, target.name)
        if let end {
            let continuation = try XCTUnwrap(b.detailTransitionForTesting)
            XCTAssertTrue(continuation === heldTransition, "工具栏切换途中不能拆下跟手层，否则会露出一帧照片墙")
            XCTAssertFalse(continuation.isInteractive)
            XCTAssertEqual(continuation.current.source.frame.width, end.width, accuracy: 2)
        }
        XCTAssertTrue(spin { b.detailTransitionForTesting == nil && b.canvas.displayedURL == target.url })
        event.point = b.canvas.convert(CGPoint(x: b.canvas.bounds.midX, y: b.canvas.bounds.midY), to: nil)
        send(b, event, .began, -0.34)
        XCTAssertTrue(b.singleControllerIsVisible)
        XCTAssertEqual(b.session.selection, [3])
        send(b, event, .cancelled)
        XCTAssertTrue(spin { b.detailTransitionForTesting == nil && b.singleControllerForTesting.view.alphaValue == 1 })
        XCTAssertTrue(b.singleControllerIsVisible)
        XCTAssertEqual(b.session.current, target)
        send(b, event, .began, -0.35)
        send(b, event, .ended)
        XCTAssertTrue(spin { b.detailTransitionForTesting == nil })
        XCTAssertTrue(b.singleControllerIsVisible)
        XCTAssertEqual(b.session.current, target)
        send(b, event, .began, -0.54)
        send(b, event, .ended)
        XCTAssertTrue(spin { b.gridControllerIsVisible && b.detailTransitionForTesting == nil })
        XCTAssertEqual(b.session.selection, group)
        XCTAssertEqual(grid.zoom, .three)
        XCTAssertEqual(grid.style, .square)
        XCTAssertTrue(grid.collection.visibleItems().allSatisfy { $0.view.alphaValue == 1 })
    }

    @MainActor
    func testZoomToFitRequiresAnotherPinchToCloseAndListRevealsOnlyAtCommit() throws {
        for i in 13...70 {
            try fm.copyItem(at: library.appendingPathComponent("Photo1.jpg"), to: library.appendingPathComponent("Photo\(i).jpg"))
        }
        let b = try wall()
        defer { b.window?.orderOut(nil) }
        b.switchMode(.list)
        b.session.selectFirst()
        b.window?.layoutIfNeeded()
        let table = b.listController.table
        let clip = try XCTUnwrap(table.enclosingScrollView?.contentView)
        let start = clip.bounds.origin
        b.openSelection()
        b.session.selectLast()
        XCTAssertTrue(spin { b.canvas.displayedImage != nil && b.detailTransitionForTesting == nil })
        let event = SampleGesture()
        event.point = b.canvas.convert(CGPoint(x: b.canvas.bounds.midX, y: b.canvas.bounds.midY), to: nil)
        send(b, event, .began, 0.7)
        send(b, event, .ended)
        XCTAssertEqual(b.canvas.zoom, 1.7, accuracy: 0.001)
        send(b, event, .began, -0.8)
        send(b, event, .changed, -0.7)
        send(b, event, .ended)
        XCTAssertEqual(b.canvas.zoom, 1)
        XCTAssertTrue(b.singleControllerIsVisible)
        let last = b.index
        send(b, event, .began, -0.4)
        XCTAssertEqual(clip.bounds.origin, start)
        if !table.isHiddenOrHasHiddenAncestor { XCTAssertEqual(table.visibleRect.origin, start) }
        send(b, event, .changed, 0.3)
        send(b, event, .ended)
        XCTAssertTrue(spin { b.detailTransitionForTesting == nil })
        // AppKit reports .zero visibleRect when hidden, even at a negative inset.
        XCTAssertEqual(clip.bounds.origin, start)
        XCTAssertTrue(table.isHiddenOrHasHiddenAncestor)
        XCTAssertTrue(b.singleControllerIsVisible)
        send(b, event, .began, -0.54)
        let closing = b.detailTransitionForTesting
        send(b, event, .ended)
        if let closing { XCTAssertTrue(b.detailTransitionForTesting === closing) }
        XCTAssertTrue(spin { b.listControllerIsVisible && b.detailTransitionForTesting == nil })
        XCTAssertTrue(table.rows(in: table.visibleRect).contains(last))
        XCTAssertEqual(b.index, last)
    }

    @MainActor
    func testMarginsFocusLossAndFolderChangesCannotOpenAReplacement() throws {
        let b = try wall()
        defer { b.window?.orderOut(nil) }
        let grid = b.gridController
        grid.setZoom(.three)
        XCTAssertTrue(spin { !grid.hasActiveZoomTransitionForTesting })
        let event = SampleGesture()
        let host = b.contentHostForTesting
        let source = try XCTUnwrap(grid.transitionSource(at: 2, in: host))
        event.point = host.convert(CGPoint(x: 3, y: source.frame.midY), to: nil)
        send(b, event, .began, 0.88)
        send(b, event, .ended)
        XCTAssertTrue(spin { !grid.pinch.isSettling })
        XCTAssertTrue(b.gridControllerIsVisible)
        XCTAssertTrue(b.session.selection.isEmpty)
        event.point = host.convert(CGPoint(x: source.frame.midX, y: source.frame.midY), to: nil)
        send(b, event, .began, 0.82)
        b.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
        send(b, event, .ended)
        XCTAssertNil(b.detailTransitionForTesting)
        XCTAssertTrue(b.gridControllerIsVisible)
        XCTAssertTrue(b.session.selection.isEmpty)
        send(b, event, .began, 0.82)
        b.open(root)
        send(b, event, .ended)
        XCTAssertTrue(spin { !b.scanning })
        XCTAssertTrue(b.gridControllerIsVisible)
        XCTAssertNil(b.detailTransitionForTesting)
        XCTAssertTrue(b.session.selection.isEmpty)
        XCTAssertTrue(grid.collection.visibleItems().allSatisfy { $0.view.alphaValue == 1 })
    }
}

extension DetailPinchTests {
    @MainActor
    private func openDetail(in b: BrowserController, list: Bool = false) throws -> SampleGesture {
        if list { b.switchMode(.list) }
        b.session.setSelection([1, 2, 4])
        b.openSelection()
        XCTAssertTrue(spin { b.canvas.displayedImage != nil && b.detailTransitionForTesting == nil })
        let e = SampleGesture()
        e.inverted = true
        e.point = b.canvas.convert(CGPoint(x: b.canvas.bounds.maxX - 5, y: b.canvas.bounds.midY), to: nil)
        return e
    }

    @MainActor
    private func drag(_ b: BrowserController, _ e: SampleGesture, _ phase: NSEvent.Phase,
                      down: CGFloat = 0, across: CGFloat = 0, inertia: NSEvent.Phase = []) {
        e.time += 0.009
        e.stagePhase = phase
        e.inertia = inertia
        e.x = across * (e.inverted ? 1 : -1)
        e.y = down * (e.inverted ? 1 : -1)
        b.window?.sendEvent(e)
    }

    @MainActor
    func testPullHoldsPhotoUnderFingersBeforeReturningToTheOriginalTile() throws {
        let b = try wall()
        defer { b.window?.orderOut(nil) }
        // The group contains a non-image. openSelection skips that item,
        // but the original group must still return in full.
        let photo = try XCTUnwrap([1, 2, 4].first(where: b.session.displayableIndices.contains))
        let e = try openDetail(in: b)
        let host = b.contentHostForTesting
        let start = b.canvas.convert(b.canvas.imageFrame, to: host)
        let h = b.canvas.bounds.height
        let grid = b.gridController
        let clip = try XCTUnwrap(grid.collection.enclosingScrollView?.contentView)
        let viewport = clip.bounds
        let title = b.window?.title
        drag(b, e, .began, down: 1)
        drag(b, e, .changed, down: h * 0.10 - 1, across: 9)
        let live = b.detailTransitionForTesting
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let effect = try XCTUnwrap(live)
            XCTAssertTrue(effect.isInteractive)
            let frame = effect.current.source.frame
            XCTAssertEqual(frame.midX, start.midX + 9, accuracy: 0.5)
            XCTAssertEqual(frame.midY, start.midY - h * 0.10, accuracy: 0.5)
            XCTAssertEqual(frame.width / start.width, 0.9, accuracy: 0.001)
            XCTAssertTrue((0.7...0.98).contains(effect.current.opacity))
            RunLoop.main.run(until: Date().addingTimeInterval(0.07))
            let shown = effect.presented.source.frame
            XCTAssertEqual(shown.midY, frame.midY, accuracy: 0.5)
            RunLoop.main.run(until: Date().addingTimeInterval(0.09))
            XCTAssertEqual(effect.presented.source.frame, shown)
        }
        drag(b, e, .changed, down: h * 0.13)
        XCTAssertTrue(b.singleControllerIsVisible)
        XCTAssertEqual(b.session.selection, IndexSet(integer: photo))
        XCTAssertEqual(b.window?.title, title)
        XCTAssertEqual(clip.bounds, viewport)
        XCTAssertFalse(b.hasFileFocus)
        let held = live?.current.source.frame
        if let live, let held {
            XCTAssertTrue(spin { abs(live.presented.source.frame.midY - held.midY) < 1 })
        }
        drag(b, e, .ended)
        XCTAssertTrue(b.gridControllerIsVisible)
        XCTAssertEqual(b.session.selection, [1, 2, 4])
        let target = try XCTUnwrap(grid.transitionSource(at: photo, in: host))
        if let live, let held {
            XCTAssertTrue(b.detailTransitionForTesting === live)
            XCTAssertFalse(live.isInteractive)
            XCTAssertEqual(live.current.source.frame.midY, held.midY, accuracy: 1)
            var lastWidth = held.width
            var sawLanding = false
            XCTAssertTrue(spin {
                let shown = live.presented.source.frame
                if b.detailTransitionForTesting == nil { return true }
                XCTAssertLessThanOrEqual(shown.width, lastWidth + 1, "收起不可先露出终点再闪回大图")
                if shown.width < held.width - 1 && shown.width > target.frame.width + 1 {
                    sawLanding = true
                    XCTAssertGreaterThan(shown.midY, held.midY)
                    XCTAssertLessThan(shown.midY, target.frame.midY)
                }
                lastWidth = shown.width
                return false
            })
            XCTAssertTrue(sawLanding)
        }
        drag(b, e, [], down: h, across: 400, inertia: .changed)
        drag(b, e, [], inertia: .ended)
        XCTAssertTrue(spin { b.detailTransitionForTesting == nil })
        XCTAssertEqual(clip.bounds, viewport)
        XCTAssertEqual(b.session.selection, [1, 2, 4])
        XCTAssertTrue(grid.collection.visibleItems().allSatisfy { $0.view.alphaValue == 1 })
    }

    @MainActor
    func testPullDecisionUsesLastPositionNotSpeedPeakOrInertia() throws {
        let b = try wall()
        defer { b.window?.orderOut(nil) }
        let e = try openDetail(in: b, list: true)
        let h = b.canvas.bounds.height
        let original = b.session.current
        let start = b.canvas.imageFrame
        for (fraction, reverse, terminal) in [(0.19, 0.0, NSEvent.Phase.ended),
                                               (0.37, 0.22, .ended), (0.30, 0.0, .cancelled)] {
            drag(b, e, .began)
            drag(b, e, .changed, down: h * fraction)
            if reverse > 0 { drag(b, e, .changed, down: -h * reverse) }
            let returning = b.detailTransitionForTesting
            let held = returning?.current.source.frame.width
            drag(b, e, terminal)
            drag(b, e, [], down: h * 0.7, inertia: .changed)
            drag(b, e, [], inertia: .ended)
            if let returning, let held {
                XCTAssertTrue(spin {
                    let width = returning.presented.source.frame.width
                    return width > held + 1 && width < start.width - 1
                })
            }
            XCTAssertTrue(spin { b.detailTransitionForTesting == nil })
            XCTAssertTrue(b.singleControllerIsVisible)
            XCTAssertEqual(b.session.current, original)
            XCTAssertEqual(b.canvas.imageFrame, start)
            XCTAssertEqual(b.singleControllerForTesting.view.alphaValue, 1)
        }
        // Turning off natural scrolling changes the event sign, not the physical gesture.
        e.inverted = false
        b.swipeTrackingEnabled = { false }
        drag(b, e, .began, down: h * 0.21)
        XCTAssertTrue(b.singleControllerIsVisible)
        drag(b, e, .ended)
        XCTAssertTrue(spin { b.detailTransitionForTesting == nil && b.listControllerIsVisible })
        XCTAssertEqual(b.session.selection, [1, 2, 4])
    }

    @MainActor
    func testDownPullCannotTakeOverAnotherAxisPanOrInterruptedGesture() throws {
        let b = try wall()
        defer { b.window?.orderOut(nil) }
        let e = try openDetail(in: b)
        let h = b.canvas.bounds.height
        let original = b.session.current
        for (x, y) in [(0, -14), (32, 2), (16, 16)] {
            drag(b, e, .began, down: CGFloat(y), across: CGFloat(x))
            drag(b, e, .changed, down: h)
            XCTAssertNil(b.detailTransitionForTesting)
            drag(b, e, .ended)
            XCTAssertTrue(b.singleControllerIsVisible)
            XCTAssertEqual(b.session.current, original)
        }
        b.canvas.setZoom(2)
        drag(b, e, .began, down: h)
        b.canvas.setZoom(1)
        drag(b, e, .changed, down: h)
        drag(b, e, .ended)
        XCTAssertNil(b.detailTransitionForTesting)
        drag(b, e, .began, down: h * 0.27)
        b.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
        drag(b, e, .changed, down: h)
        drag(b, e, .ended)
        XCTAssertNil(b.detailTransitionForTesting)
        XCTAssertTrue(b.singleControllerIsVisible)
        drag(b, e, .began, down: h * 0.27)
        b.window?.setContentSize(NSSize(width: 1000, height: 620))
        b.window?.layoutIfNeeded()
        drag(b, e, .ended)
        XCTAssertTrue(b.singleControllerIsVisible)
        XCTAssertEqual(b.session.current, original)
        XCTAssertNil(b.detailTransitionForTesting)
        XCTAssertEqual(b.singleControllerForTesting.view.alphaValue, 1)
    }
}

extension DetailPinchTests {
    @MainActor
    func testSpreadSpeedFollowsTheTileAndRetainsThePixelUnderThePointer() throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        let b = try wall()
        let w = try XCTUnwrap(b.window)
        defer { w.orderOut(nil) }
        let g = b.gridController, host = b.contentHostForTesting
        g.setZoom(.three)
        g.setStyle(.square)
        let e = SampleGesture()
        for width: CGFloat in [1070, 1520] {
            w.setFrame(NSRect(x: 0, y: 0, width: width, height: 960), display: true)
            w.layoutIfNeeded()
            XCTAssertTrue(spin { !g.hasActiveZoomTransitionForTesting && g.transitionSource(at: 4, in: host) != nil })
            let start = try XCTUnwrap(g.transitionSource(at: 4, in: host))
            let point = CGPoint(x: start.frame.midX - start.frame.width * 0.12, y: start.frame.midY)
            e.point = host.convert(point, to: nil)
            let pixel = (point.x - start.imageFrame.minX) / start.imageFrame.width
            let title = w.title
            send(b, e, .began)
            var previous = start.frame.width
            for n in 1...40 {
                send(b, e, .changed, 0.01)
                if n < 3 { continue }
                let source = try XCTUnwrap(b.detailTransitionForTesting?.current.source)
                let factor = max(source.frame.width / start.frame.width, source.frame.height / start.frame.height)
                XCTAssertGreaterThanOrEqual(source.frame.width, previous - 0.1)
                XCTAssertLessThanOrEqual(factor, 1 + CGFloat(n) * 0.0075 + 0.001,
                                        "缩略图不可按整个窗口的距离倍增")
                XCTAssertEqual(source.imageFrame.minX + pixel * source.imageFrame.width, point.x, accuracy: 1)
                previous = source.frame.width
            }
            let effect = try XCTUnwrap(b.detailTransitionForTesting)
            let live = effect.current.source
            XCTAssertGreaterThan(live.frame.width, start.frame.width * 1.08)
            XCTAssertTrue(spin { abs(effect.presented.source.frame.width - live.frame.width) < 1 })
            send(b, e, .changed, 0.45)
            XCTAssertTrue(b.gridControllerIsVisible)
            XCTAssertEqual(w.title, title)
            send(b, e, .changed, -0.59)
            XCTAssertLessThan(effect.current.source.frame.width, live.frame.width)
            send(b, e, .ended)
            XCTAssertTrue(spin { b.detailTransitionForTesting == nil })
            XCTAssertTrue(b.gridControllerIsVisible)
            XCTAssertEqual(w.title, title)
        }
    }

    @MainActor
    func testClosingPinchTracksPointerInsteadOfAttractingToDistantThumbnail() throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        let b = try wall()
        defer { b.window?.orderOut(nil) }
        let e = try openDetail(in: b)
        let host = b.contentHostForTesting
        let original = b.canvas.imageFrame
        let start = b.canvas.convert(original, to: host)
        let focus = CGPoint(x: start.minX + start.width * 0.28, y: start.minY + start.height * 0.42)
        e.point = host.convert(focus, to: nil)
        send(b, e, .began)
        for _ in 0..<25 { send(b, e, .changed, -0.01) }
        let transition = try XCTUnwrap(b.detailTransitionForTesting)
        let frame = transition.current.source.frame
        XCTAssertEqual(frame.width / start.width, 1 - 0.225 * 0.75, accuracy: 0.001)
        XCTAssertEqual(frame.minX + frame.width * 0.28, focus.x, accuracy: 1)
        XCTAssertEqual(frame.minY + frame.height * 0.42, focus.y, accuracy: 1)
        XCTAssertTrue(spin { abs(transition.presented.source.frame.width - frame.width) < 1 })
        send(b, e, .changed, -0.4)
        XCTAssertTrue(b.singleControllerIsVisible)
        send(b, e, .changed, 0.5)
        send(b, e, .ended)
        XCTAssertTrue(spin { b.detailTransitionForTesting == nil })
        XCTAssertTrue(b.singleControllerIsVisible)
        XCTAssertEqual(b.canvas.imageFrame, original)
    }
}

extension DetailPinchTests {
    @MainActor
    func testCatchingShortPullUsesVisibleDistanceAndHorizontalInputTakesTheCanvas() throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        let b = try wall()
        defer { b.window?.orderOut(nil) }
        b.swipeTrackingEnabled = { true }
        let e = try openDetail(in: b)
        let h = b.canvas.bounds.height
        let start = b.canvas.convert(b.canvas.imageFrame, to: b.contentHostForTesting)
        drag(b, e, .began, down: h * 0.18)
        drag(b, e, .ended)
        let returning = try XCTUnwrap(b.detailTransitionForTesting)
        XCTAssertTrue(spin { start.midY - returning.current.source.frame.midY < h * 0.15 })
        let visible = returning.current.source.frame
        XCTAssertGreaterThan(start.midY - visible.midY, 2)
        drag(b, e, .began)
        drag(b, e, .changed, down: 6)
        XCTAssertTrue(b.detailTransitionForTesting === returning)
        XCTAssertEqual(returning.current.source.frame.midY, visible.midY - 6, accuracy: 0.5)
        let caught = returning.current.source.frame
        RunLoop.main.run(until: Date().addingTimeInterval(0.09))
        XCTAssertEqual(returning.presented.source.frame.midY, caught.midY, accuracy: 1)
        drag(b, e, .ended)
        XCTAssertTrue(b.singleControllerIsVisible)
        drag(b, e, .began, across: -20)
        XCTAssertNil(b.detailTransitionForTesting)
        XCTAssertEqual(b.singleControllerForTesting.pager.offset, -20, accuracy: 0.5)
        XCTAssertEqual(b.singleControllerForTesting.view.alphaValue, 1)
        drag(b, e, .cancelled)
        XCTAssertTrue(spin { b.singleControllerForTesting.pager.offset == 0 })
        drag(b, e, .began, down: h * 0.14)
        drag(b, e, .ended)
        drag(b, e, .began, down: h * 0.09)
        drag(b, e, .ended)
        XCTAssertTrue(spin { b.gridControllerIsVisible && b.detailTransitionForTesting == nil })
        XCTAssertEqual(b.session.selection, [1, 2, 4])
    }

    @MainActor
    func testSecondPinchGrabsOnlyTheReturningPhotoAndNotItsNeighbour() throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        let b = try wall()
        defer { b.window?.orderOut(nil) }
        let g = b.gridController, host = b.contentHostForTesting
        g.setZoom(.three)
        XCTAssertTrue(spin { !g.hasActiveZoomTransitionForTesting && g.thumbnail(at: 4) != nil })
        let start = try XCTUnwrap(g.transitionSource(at: 4, in: host))
        let neighbour = try XCTUnwrap(g.transitionSource(at: 3, in: host))
        let e = SampleGesture()
        e.point = host.convert(CGPoint(x: start.frame.midX, y: start.frame.midY), to: nil)
        send(b, e, .began, 0.53)
        let held = try XCTUnwrap(b.detailTransitionForTesting)
        let wide = held.current.source.frame.width
        send(b, e, .ended)
        XCTAssertTrue(spin { held.current.source.frame.width < wide - 3 })
        let width = held.current.source.frame.width
        XCTAssertGreaterThan(width, start.frame.width + 2)
        send(b, e, .began)
        XCTAssertTrue(held === b.detailTransitionForTesting)
        XCTAssertEqual(held.current.source.frame.width, width, accuracy: 0.5)
        send(b, e, .changed, 0.04)
        XCTAssertGreaterThan(held.current.source.frame.width, width)
        send(b, e, .ended)
        XCTAssertTrue(b.gridControllerIsVisible)
        e.point = host.convert(CGPoint(x: neighbour.frame.midX, y: neighbour.frame.midY), to: nil)
        send(b, e, .began, 0.42)
        XCTAssertFalse(held === b.detailTransitionForTesting)
        XCTAssertEqual(b.detailTransitionForTesting?.item, b.session.item(at: 3))
        send(b, e, .ended)
        XCTAssertTrue(spin { b.detailTransitionForTesting == nil })
        XCTAssertTrue(b.gridControllerIsVisible)
    }
}
