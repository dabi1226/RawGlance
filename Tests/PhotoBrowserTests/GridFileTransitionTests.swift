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
    func testWatcherInsertionAndRemovalMoveDisplayedTilesWithoutTakingSelection() throws {
        let b = try makeBrowser()
        defer { b.window?.orderOut(nil) }
        let wall = b.gridController
        let original = b.session.items
        let selected = try XCTUnwrap(b.session.currentURL)
        let offset = wall.collection.visibleRect.minY
        let file = library.appendingPathComponent("000.jpg")
        let incoming = try writeJPEG(root.appendingPathComponent("incoming.jpg"), width: 80, height: 50)
        let oldCell = try cell(wall, at: 2)
        let origin = oldCell.view.frame.midX
        XCTAssertNotNil(oldCell.displayedContent(for: original[2])?.image)
        // An evicted cache entry must not make an already displayed survivor blink.
        ThumbnailMemoryStore.shared.removeAll()
        let refresh = b.session.onChange
        var hadImageOnPublication: Bool?
        b.session.onChange = { [weak b] in
            refresh?()
            guard let b, b.session.items.count == original.count + 1, hadImageOnPublication == nil else { return }
            let view = wall.collection.item(at: IndexPath(item: 3, section: 0)) as? MediaGridItem
            hadImageOnPublication = view?.displayedContent(for: original[2])?.image != nil
        }
        defer { b.session.onChange = refresh }
        try fm.moveItem(at: incoming, to: file)
        XCTAssertTrue(spin(seconds: 6) { b.session.index(of: file) == 1 })
        XCTAssertEqual(hadImageOnPublication, true)
        XCTAssertEqual(b.session.currentURL, selected)
        XCTAssertTrue(wall.fileTransition.isAnimating)
        let pushed = try cell(wall, at: 3)
        let layer = try XCTUnwrap(pushed.view.layer)
        let appearing = try XCTUnwrap(try cell(wall, at: 1).view.layer)
        let final = pushed.view.frame.midX
        XCTAssertGreaterThan(final, origin)
        CATransaction.flush()
        var xs: [CGFloat] = []
        var sawInsert = false
        let limit = CACurrentMediaTime() + 1
        while wall.fileTransition.isAnimating && CACurrentMediaTime() < limit {
            RunLoop.main.run(until: Date().addingTimeInterval(0.008))
            XCTAssertEqual(wall.collection.visibleRect.minY, offset, accuracy: 0.5)
            XCTAssertEqual(pushed.representedURL, selected)
            if let opacity = appearing.presentation()?.opacity, opacity > 0 && opacity < 1 { sawInsert = true }
            if let current = layer.presentation() {
                let x = final + current.position.x - layer.position.x
                if x > origin + 0.1 && x < final - 0.1 { xs.append(x) }
            }
        }
        XCTAssertTrue(sawInsert)
        XCTAssertGreaterThan(xs.count, 1)
        XCTAssertTrue(zip(xs, xs.dropFirst()).allSatisfy { $0 <= $1 + 0.5 })
        b.session.select(file)
        try fm.moveItem(at: file, to: incoming)
        XCTAssertTrue(spin(seconds: 6) { b.session.index(of: file) == nil })
        XCTAssertTrue(b.session.selection.isEmpty, "外部删除不应给下一次删除键选择新目标")
        let ghost = try XCTUnwrap(wall.fileTransition.fading[file])
        let returned = try XCTUnwrap(try cell(wall, at: 2).view.layer)
        XCTAssertTrue(spin(seconds: 0.45) {
            guard let alpha = ghost.presentation()?.opacity, let p = returned.presentation() else { return false }
            return alpha > 0 && alpha < 1 && p.position.x > returned.position.x + 1
        })
        XCTAssertTrue(spin { !wall.fileTransition.isAnimating })
        XCTAssertNil(ghost.superlayer)
        XCTAssertEqual(b.session.items.map(\.url), original.map(\.url))
        for case let item as MediaGridItem in wall.collection.visibleItems() {
            let row = try XCTUnwrap(wall.collection.indexPath(for: item)?.item)
            XCTAssertEqual(item.representedURL, original[row].url)
        }
    }

    @MainActor
    func testBatchWrapDoesNotFlyAcrossOtherRowsAndNavigationRemovesTemporaryLayers() throws {
        let b = try makeBrowser()
        defer { b.window?.orderOut(nil) }
        let wall = b.gridController
        wall.view.layer?.speed = 0.4
        defer { wall.view.layer?.speed = 1 }
        let old = b.session.items
        let watched = old[4]
        let incoming = ["000.jpg", "001.jpg"].map { library.appendingPathComponent($0) }
        for file in incoming { try writeJPEG(file, width: 30, height: 30) }
        b.reloadFolder()
        XCTAssertTrue(spin { !b.scanning && b.session.items.count == old.count + 2 })
        let cell = try cell(wall, at: 6)
        XCTAssertEqual(cell.representedURL, watched.url)
        let layer = try XCTUnwrap(cell.view.layer)
        let group = try XCTUnwrap(layer.animation(forKey: "RawGlance.fileChange") as? CAAnimationGroup)
        let fade = try XCTUnwrap(group.animations?.compactMap { $0 as? CAKeyframeAnimation }
            .first { $0.keyPath == "opacity" })
        XCTAssertEqual(fade.values as? [NSNumber], [1, 0, 0, 1])
        XCTAssertTrue(spin(seconds: 1) { (layer.presentation()?.opacity ?? 1) < 0.03 })
        b.open(root)
        XCTAssertFalse(wall.fileTransition.isAnimating)
        XCTAssertNil(layer.animation(forKey: "RawGlance.fileChange"))
        XCTAssertTrue(wall.fileTransition.fading.isEmpty)
    }

    @MainActor
    func testEmptyFolderFirstAndLastItemAnimateOnlyWithAvailableMemory() throws {
        let b = try makeBrowser()
        defer { b.window?.orderOut(nil) }
        let empty = root.appendingPathComponent("blank", isDirectory: true)
        try fm.createDirectory(at: empty, withIntermediateDirectories: true)
        b.open(empty)
        XCTAssertTrue(spin { !b.scanning && b.session.items.isEmpty })
        let wall = b.gridController
        XCTAssertFalse(wall.fileTransition.isAnimating, "进入空文件夹本身不能播删除动画")
        let target = empty.appendingPathComponent("single.jpg")
        try writeJPEG(target, width: 42, height: 28)
        b.reloadFolder()
        XCTAssertTrue(spin { !b.scanning && b.session.items.count == 1 })
        let image = try XCTUnwrap(try cell(wall, at: 0).view.layer)
        XCTAssertTrue(spin(seconds: 0.4) {
            guard let alpha = image.presentation()?.opacity else { return false }
            return alpha > 0 && alpha < 1
        })
        XCTAssertTrue(spin { !wall.fileTransition.isAnimating })
        try fm.removeItem(at: target)
        b.reloadFolder()
        XCTAssertTrue(spin { !b.scanning && b.session.items.isEmpty })
        let ghost = try XCTUnwrap(wall.fileTransition.fading[target])
        XCTAssertTrue(spin { ghost.superlayer == nil })
        b.updateMemoryPressure(.warning)
        defer { b.updateMemoryPressure(.normal) }
        try writeJPEG(target, width: 33, height: 28)
        b.reloadFolder()
        XCTAssertTrue(spin { !b.scanning && b.session.items.count == 1 })
        XCTAssertFalse(wall.fileTransition.isAnimating)
        XCTAssertTrue(wall.fileTransition.fading.isEmpty)
        XCTAssertTrue(b.session.selection.isEmpty)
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
