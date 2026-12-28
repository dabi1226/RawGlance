import AppKit
import XCTest
@testable import PhotoBrowser
@testable import PhotoBrowserCore

final class GridFileTransitionTests: WallTestCase {
    private lazy var bin = root.appendingPathComponent("TestTrash", isDirectory: true)
    private lazy var operations = FileOperations(trashDirectory: bin)

    @MainActor
    private func makeBrowser() throws -> BrowserController {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        try fm.createDirectory(at: bin, withIntermediateDirectories: false)
        weak var owner: NSWindow?
        let browser = BrowserController(fileOperations: operations, commandWindow: { owner })
        let window = try XCTUnwrap(browser.window)
        owner = window
        window.setContentSize(NSSize(width: 1120, height: 740))
        window.makeKeyAndOrderFront(nil)
        browser.open(library)
        let wall = browser.gridController
        XCTAssertTrue(spin { !browser.scanning && wall.thumbnail(at: 5) != nil && wall.thumbnail(at: 2) != nil })
        window.layoutIfNeeded()
        browser.session.select(index: 2)
        return browser
    }

    @MainActor
    private func cell(_ grid: MediaGridViewController, at index: Int) throws -> MediaGridItem {
        try XCTUnwrap(grid.collection.item(at: IndexPath(item: index, section: 0)) as? MediaGridItem)
    }

    @MainActor
    func testOnlySuccessfulFilesFadeAndFolderNavigationLeavesNoGhosts() throws {
        let b = try makeBrowser()
        let window = try XCTUnwrap(b.window)
        defer { window.orderOut(nil) }
        let wall = b.gridController
        let first = b.session.items[2].url
        let replaced = b.session.items[3].url
        b.session.setSelection(IndexSet([2, 3]))
        try Data([8, 9]).write(to: replaced, options: .atomic)
        let reloads = wall.fullReloadCountForTesting
        b.moveToTrash()
        XCTAssertTrue(spin { !self.operations.hasPendingWrites && !b.scanning &&
            b.session.item(at: 2)?.url == replaced && b.session.item(at: 2)?.size == 2 })
        XCTAssertEqual(wall.fullReloadCountForTesting, reloads + 1, "核对替换的照片不应再次重建整面墙")
        let ghost = try XCTUnwrap(wall.fileTransition.fading[first])
        XCTAssertNil(wall.fileTransition.fading[replaced])
        XCTAssertTrue(b.deletionTargets.isEmpty)
        XCTAssertEqual(try Data(contentsOf: replaced), Data([8, 9]))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: bin.path), [first.lastPathComponent])
        b.open(root)
        XCTAssertFalse(wall.fileTransition.isAnimating)
        XCTAssertNil(ghost.superlayer)
        XCTAssertTrue(spin { !b.scanning })
        XCTAssertTrue(b.deletionTargets.isEmpty)
    }

    @MainActor
    func testHitTestFollowsTheWrappingTileAndZoomInterruptsWithoutResurrectingIt() throws {
        let b = try makeBrowser()
        defer { b.window?.orderOut(nil) }
        let grid = b.gridController
        let old = b.session.items[5]
        b.moveToTrash()
        XCTAssertTrue(spin { !self.operations.hasPendingWrites && !b.scanning })
        let crossing = try cell(grid, at: 4)
        XCTAssertEqual(crossing.representedURL, old.url)
        let layer = try XCTUnwrap(crossing.view.layer)
        CATransaction.flush()
        XCTAssertTrue(spin(seconds: 0.25) {
            guard let moving = layer.presentation() else { return false }
            let dx = moving.position.x - layer.position.x
            guard abs(dx) > crossing.view.frame.width * 0.6 && moving.zPosition > 0 else { return false }
            let point = CGPoint(x: crossing.photoFrameInCollection.midX + dx,
                                y: crossing.photoFrameInCollection.midY + moving.position.y - layer.position.y)
            return grid.fileTransition.hitTest(point, in: grid.collection) == 4
        })
        let fading = try XCTUnwrap(grid.fileTransition.fading.values.first)
        b.stepZoomForTesting(-1)
        XCTAssertFalse(grid.fileTransition.isAnimating)
        XCTAssertNil(fading.superlayer)
        XCTAssertTrue(spin { !grid.hasActiveZoomTransitionForTesting })
        for case let visible as MediaGridItem in grid.collection.visibleItems() {
            let index = try XCTUnwrap(grid.collection.indexPath(for: visible)?.item)
            XCTAssertEqual(visible.representedURL, b.session.item(at: index)?.url)
        }
    }

    @MainActor
    func testDoubleClickDuringWrapKeepsFirstPhotoEvenIfAnimationEndsBetweenClicks() throws {
        let b = try makeBrowser()
        let window = try XCTUnwrap(b.window)
        defer { window.orderOut(nil) }
        let grid = b.gridController, collection = grid.collection
        let expected = b.session.items[5].url
        grid.view.layer?.speed = 0.25
        defer { grid.view.layer?.speed = 1 }
        b.moveToTrash()
        XCTAssertTrue(spin { !self.operations.hasPendingWrites && !b.scanning })
        let moving = try cell(grid, at: 4)
        let layer = try XCTUnwrap(moving.view.layer)
        CATransaction.flush()
        var hit: NSPoint?
        XCTAssertTrue(spin(seconds: 1) {
            guard let p = layer.presentation(), p.zPosition > 0 else { return false }
            let point = NSPoint(x: moving.photoFrameInCollection.midX + p.position.x - layer.position.x,
                                y: moving.photoFrameInCollection.midY + p.position.y - layer.position.y)
            guard let beneath = collection.indexPathForItem(at: point), beneath.item != 4,
                  grid.fileTransition.hitTest(point, in: collection) == 4 else { return false }
            hit = point
            return true
        })
        let point = try XCTUnwrap(hit)
        let source = try XCTUnwrap(grid.transitionSource(at: 4, in: collection))
        XCTAssertEqual(source.frame.midX, point.x, accuracy: 5)
        XCTAssertEqual(source.frame.midY, point.y, accuracy: 5)
        let location = collection.convert(point, to: nil)
        func click(_ count: Int) throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: count, clickCount: count, pressure: 1))
                if type == .leftMouseDown { collection.mouseDown(with: event) }
                else { collection.mouseUp(with: event) }
            }
        }
        try click(1)
        XCTAssertEqual(b.deletionTargets, [expected])
        XCTAssertTrue(grid.fileTransition.isAnimating, "第一次点击不能让正在补位的照片跳到终点")
        grid.fileTransition.finish()
        try click(2)
        XCTAssertTrue(b.singleControllerIsVisible)
        XCTAssertTrue(spin { b.canvas.displayedURL == expected })
        XCTAssertEqual(b.deletionTargets, [expected])
    }

    @MainActor
    func testRapidSecondTrashContinuesFromMidFlightAndScrollCancelsTheEffect() throws {
        for n in 1...18 {
            try fm.copyItem(at: library.appendingPathComponent("Photo1.jpg"),
                            to: library.appendingPathComponent("Z\(n).jpg"))
        }
        let b = try makeBrowser()
        defer { b.window?.orderOut(nil) }
        let grid = b.gridController
        let photos = b.session.items
        let original = try XCTUnwrap(cell(grid, at: 4).view.layer).position.x
        let pitch = try original - XCTUnwrap(cell(grid, at: 3).view.layer).position.x
        b.moveToTrash()
        XCTAssertTrue(spin { !self.operations.hasPendingWrites && !b.scanning })
        CATransaction.flush()
        let previous = try cell(grid, at: 3)
        let layer = try XCTUnwrap(previous.view.layer)
        XCTAssertEqual(previous.representedURL, photos[4].url)
        XCTAssertTrue(spin(seconds: 0.25) {
            guard let active = layer.presentation() else { return false }
            return active.position.x > layer.position.x + 10 && active.position.x < original - 2
        })
        let firstGhost = try XCTUnwrap(grid.fileTransition.fading[photos[2].url])
        b.moveToTrash()
        XCTAssertTrue(spin { !self.operations.hasPendingWrites })
        XCTAssertNil(firstGhost.superlayer)
        let secondGhost = try XCTUnwrap(grid.fileTransition.fading[photos[3].url])
        let arriving = try cell(grid, at: 2)
        XCTAssertEqual(arriving.representedURL, photos[4].url)
        let arrivingLayer = try XCTUnwrap(arriving.view.layer)
        let motion = try XCTUnwrap((arrivingLayer.animationKeys() ?? []).compactMap {
            (arrivingLayer.animation(forKey: $0) as? CAAnimationGroup)?.animations?.first as? CABasicAnimation
        }.first { $0.keyPath == "position" })
        let start = try XCTUnwrap((motion.fromValue as? NSValue)?.pointValue)
        XCTAssertGreaterThan(start.x, pitch + arrivingLayer.position.x)
        XCTAssertLessThan(start.x, original)
        let clip = try XCTUnwrap(grid.collection.enclosingScrollView?.contentView)
        grid.scrollToOffsetForTesting(140)
        XCTAssertEqual(clip.bounds.minY, 140, accuracy: 1)
        XCTAssertNil(secondGhost.superlayer)
        XCTAssertFalse(grid.fileTransition.isAnimating)
        XCTAssertEqual(b.deletionTargets, [photos[4].url])
    }

    @MainActor
    func testTrashAndPutBackSlideTheSamePhotosAndRemoveTemporaryLayers() throws {
        let b = try makeBrowser()
        defer { b.window?.orderOut(nil) }
        let wall = b.gridController
        let viewport = wall.collection.visibleRect
        let old = b.session.items
        let target = old[2].url
        let first = try cell(wall, at: 3).view.frame
        let wrapped = try cell(wall, at: 5).view.frame
        b.moveToTrash()
        XCTAssertTrue(spin { !self.operations.hasPendingWrites && !b.scanning })
        XCTAssertEqual(b.session.currentURL, old[3].url)
        let departing = try XCTUnwrap(wall.fileTransition.fading[target])
        XCTAssertNotNil(departing.contents)
        let left = try cell(wall, at: 2)
        let up = try cell(wall, at: 4)
        XCTAssertEqual(left.representedURL, old[3].url)
        XCTAssertEqual(up.representedURL, old[5].url)
        let leftLayer = try XCTUnwrap(left.view.layer)
        let upLayer = try XCTUnwrap(up.view.layer)
        CATransaction.flush()
        var progress: [CGFloat] = []
        var sawFade = false
        let end = CACurrentMediaTime() + 0.55
        while wall.fileTransition.isAnimating && CACurrentMediaTime() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.008))
            XCTAssertEqual(wall.collection.visibleRect, viewport)
            if let alpha = departing.presentation()?.opacity, alpha > 0 && alpha < 1 { sawFade = true }
            guard let a = leftLayer.presentation(), let z = upLayer.presentation() else { continue }
            let x = (a.position.x - leftLayer.position.x) / (first.midX - left.view.frame.midX)
            let y = (z.position.y - upLayer.position.y) / (wrapped.midY - up.view.frame.midY)
            if x > 0.01 && x < 0.99 {
                XCTAssertEqual(x, y, accuracy: 0.06, "跨行与同排补位必须同步")
                XCTAssertGreaterThan(z.zPosition, 0)
                XCTAssertLessThanOrEqual(x, (progress.last ?? 1) + 0.002)
                progress.append(x)
            }
        }
        XCTAssertGreaterThan(progress.count, 1)
        XCTAssertTrue(sawFade)
        XCTAssertNil(departing.superlayer)
        XCTAssertFalse(wall.fileTransition.isAnimating)
        XCTAssertEqual(leftLayer.presentation()?.position, leftLayer.position)
        b.putBackLastTrash()
        XCTAssertTrue(spin { !self.operations.hasPendingWrites && !b.scanning })
        XCTAssertTrue(wall.fileTransition.isAnimating)
        let back = try cell(wall, at: 3)
        XCTAssertEqual(back.representedURL, old[3].url)
        let backLayer = try XCTUnwrap(back.view.layer)
        XCTAssertTrue(spin(seconds: 0.3) { (backLayer.presentation()?.position.x ?? .infinity) < backLayer.position.x - 1 })
        XCTAssertTrue(spin { !wall.fileTransition.isAnimating })
        XCTAssertEqual(back.view.frame, first)
        XCTAssertEqual(wall.collection.visibleRect, viewport)
        XCTAssertEqual(b.session.items.map(\.url), old.map(\.url))
    }
}
