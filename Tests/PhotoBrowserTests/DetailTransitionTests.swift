import AppKit
import XCTest
@testable import PhotoBrowser
@testable import PhotoBrowserCore

final class DetailTransitionTests: WallTestCase {
    @MainActor
    func testMountedBrowserRebindsShiftedFilesWhileDetailIsOpen() throws {
        let browser = try populatedWindow()
        let window = try XCTUnwrap(browser.window)
        defer { window.orderOut(nil) }
        for mode in [ViewMode.grid, .list] {
            browser.switchMode(mode)
            let photos = browser.session.items.filter(\.isPhoto)
            let target = photos[3]
            let old = try XCTUnwrap(browser.session.index(of: target.url))
            browser.activateItem(target)
            XCTAssertTrue(spin { browser.canvas.displayedURL == target.url })
            try fm.removeItem(at: photos[0].url)
            browser.reloadFolder()
            XCTAssertTrue(spin { !browser.scanning && browser.session.index(of: target.url) == old - 1 })
            window.setContentSize(NSSize(width: window.frame.width - 120, height: 650))
            window.layoutIfNeeded()
            XCTAssertTrue(browser.singleControllerIsVisible)
            XCTAssertEqual(browser.deletionTargets, [target.url])
            let grid = browser.gridController
            if mode == .grid {
                XCTAssertTrue(grid.thumbnails.isPausedForTesting)
                XCTAssertEqual(grid.collection.numberOfItems(inSection: 0), browser.session.items.count)
                for case let cell as MediaGridItem in grid.collection.visibleItems() {
                    let path = try XCTUnwrap(grid.collection.indexPath(for: cell))
                    XCTAssertEqual(cell.representedURL, browser.session.item(at: path.item)?.url)
                }
            } else {
                XCTAssertEqual(browser.listController.table.numberOfRows, browser.session.items.count)
                XCTAssertTrue(browser.listController.thumbnails.isPausedForTesting)
            }
            browser.goBack()
            XCTAssertEqual(browser.session.currentURL, target.url)
            XCTAssertTrue(spin { mode == .grid ? grid.thumbnail(at: old - 1) != nil :
                browser.listController.thumbnail(at: old - 1) != nil })
        }
    }

    @MainActor
    func testMagnifiedPhotoOwnsBothEdgesEvenAfterHover() throws {
        let browser = try populatedWindow()
        let window = try XCTUnwrap(browser.window)
        defer { window.orderOut(nil) }
        let photos = browser.session.items.filter(\.isPhoto)
        browser.activateItem(photos[2])
        let canvas = browser.canvas
        XCTAssertTrue(spin { canvas.displayedImage != nil && browser.detailTransitionForTesting == nil })
        let single = browser.singleControllerForTesting
        canvas.setZoom(2)
        window.layoutIfNeeded()
        for x in [CGFloat(30), canvas.bounds.width - 30] {
            let point = CGPoint(x: x, y: canvas.bounds.midY)
            single.simulateHoverInCanvasForTesting(at: point)
            let host = try XCTUnwrap(single.view.superview)
            XCTAssertTrue(single.view.hitTest(canvas.convert(point, to: host)) === canvas)
        }
        canvas.setZoom(1)
        XCTAssertTrue(single.canStepPreviousForTesting && single.canStepNextForTesting)
    }

    private func populatedWindow() throws -> BrowserController {
        let browser = BrowserController()
        browser.showWindow(nil)
        let window = try XCTUnwrap(browser.window)
        window.setContentSize(NSSize(width: 1180, height: 700))
        window.makeKeyAndOrderFront(nil)
        browser.open(library)
        XCTAssertTrue(spin { !browser.scanning && !browser.session.items.isEmpty })
        XCTAssertTrue(browser.session.selection.isEmpty)
        browser.session.selectFirst()
        window.layoutIfNeeded()
        return browser
    }

    /// Exercise the actual window key monitor and the canvas responder. A
    /// synchronous shrink followed by a compensating resize must fail too.
    @MainActor
    private func pressSpaceTrackingFrame(_ browser: BrowserController, opening: Bool) throws {
        let window = try XCTUnwrap(browser.window)
        window.layoutIfNeeded()
        let frame = window.frame
        let collapsed = browser.sidebarCollapsed
        let sidebarWidth = browser.sidebar.frame.width
        let file = try XCTUnwrap(browser.session.currentURL)
        let phase = opening ? "展开大图" : "收起大图"
        let observer = NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification, object: window, queue: nil
        ) { notification in
            MainActor.assumeIsolated {
                XCTAssertEqual((notification.object as? NSWindow)?.frame, frame, "\(phase)过程中窗口尺寸被改写")
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
        NSApp.sendEvent(event)
        XCTAssertEqual(browser.singleControllerIsVisible, opening)
        XCTAssertEqual(browser.gridControllerIsVisible, !opening)
        XCTAssertEqual(window.frame, frame, "\(phase)按键返回前窗口不应改变")

        // Sample across the 0.23 s transition and the deferred resize/layout work.
        let end = CACurrentMediaTime() + 0.45
        repeat {
            window.layoutIfNeeded()
            XCTAssertEqual(window.frame, frame, "\(phase)期间或延迟布局后窗口不能跳动")
            XCTAssertEqual(browser.sidebarCollapsed, collapsed)
            if !collapsed {
                XCTAssertEqual(browser.sidebar.frame.width, sidebarWidth, accuracy: 0.5, "\(phase)时侧栏不能改宽")
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        } while CACurrentMediaTime() < end
        XCTAssertEqual(window.frame, frame)
        XCTAssertEqual(browser.session.currentURL, file)
        XCTAssertEqual(browser.singleControllerIsVisible, opening)
        XCTAssertEqual(browser.gridControllerIsVisible, !opening)
        if opening { XCTAssertEqual(browser.canvas.displayedURL, file) }
        XCTAssertNil(browser.detailTransitionForTesting)
    }

    @MainActor
    func testDetailMessageHasAReadableBackdropAndDoesNotBlockThePlayer() throws {
        let b = try populatedWindow()
        let window = try XCTUnwrap(b.window)
        defer { window.orderOut(nil) }
        let bar = b.statusBarForTesting
        let background = b.detailStatusBackgroundForTesting
        XCTAssertTrue(background.isHidden)
        b.openItem()
        XCTAssertTrue(spin { b.detailTransitionForTesting == nil && b.canvas.displayedImage != nil })
        let before = b.canvas.bounds
        b.reportStatusFromAuxiliaryWindow(L("已移到废纸篓 %@ 项，可按 ⌘Z 放回", "1"))
        window.layoutIfNeeded()
        XCTAssertFalse(background.isHidden)
        XCTAssertTrue(bar.bounds.contains(background.frame))
        XCTAssertGreaterThan(background.frame.width, 80)
        let point = bar.convert(NSPoint(x: background.frame.midX, y: background.frame.midY), to: bar.superview)
        XCTAssertNil(bar.hitTest(point))
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: name)
            window.layoutIfNeeded()
            let color = try XCTUnwrap(background.layer?.backgroundColor)
            XCTAssertGreaterThan(color.alpha * background.alphaValue, 0.85)
            XCTAssertEqual(b.canvas.bounds, before)
        }
        b.goBack()
        XCTAssertTrue(background.isHidden)
        XCTAssertFalse(bar.isHidden)
    }

    @MainActor
    func testSpaceRoundTripPreservesWideWindowAndSidebarThroughoutTransition() throws {
        let browser = try populatedWindow()
        let window = try XCTUnwrap(browser.window)
        defer { window.orderOut(nil) }
        let available = try XCTUnwrap(window.screen).visibleFrame
        window.setFrame(available, display: true, animate: false)
        window.layoutIfNeeded()
        XCTAssertEqual(window.frame.width, available.width, accuracy: 1)
        XCTAssertFalse(window.styleMask.contains(.fullScreen))
        XCTAssertFalse(browser.sidebarCollapsed)
        XCTAssertGreaterThan(browser.sidebar.frame.width, 0)
        XCTAssertTrue(spin { browser.gridController.thumbnail(at: browser.index) != nil })
        try pressSpaceTrackingFrame(browser, opening: true)
        try pressSpaceTrackingFrame(browser, opening: false)
    }

    @MainActor
    func testSpaceReturnRespectsManualWindowResizeInDetailWithSidebarCollapsed() throws {
        let browser = try populatedWindow()
        let window = try XCTUnwrap(browser.window)
        defer { window.orderOut(nil) }
        if !browser.sidebarCollapsed { browser.toggleSidebar() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))
        window.layoutIfNeeded()
        XCTAssertTrue(browser.sidebarCollapsed)
        XCTAssertTrue(spin { browser.gridController.thumbnail(at: browser.index) != nil })
        try pressSpaceTrackingFrame(browser, opening: true)

        let available = try XCTUnwrap(window.screen).visibleFrame
        let resized = available.insetBy(dx: 40, dy: 40)
        let original = window.frame
        window.setFrame(resized, display: true, animate: false)
        window.layoutIfNeeded()
        XCTAssertNotEqual(window.frame.size, original.size)
        XCTAssertEqual(window.frame.width, resized.width, accuracy: 1)
        XCTAssertTrue(browser.sidebarCollapsed)
        let userFrame = window.frame
        try pressSpaceTrackingFrame(browser, opening: false)
        XCTAssertEqual(window.frame, userFrame, "退出大图应保留用户刚调整的尺寸和位置")
    }

    @MainActor
    func testWindowFrameRestoresOnOriginalDisplayWithoutDefaultSizeCap() {
        let main = NSRect(x: 0, y: 40, width: 1440, height: 860)
        let other = NSRect(x: -2560, y: 0, width: 2560, height: 1400)
        let large = NSRect(x: -2400, y: 70, width: 2200, height: 1250)
        func restore(_ frame: NSRect?, _ screens: [NSRect]) -> NSRect {
            BrowserController.restoredFrame(saved: frame, initial: .zero, screens: screens, fallback: main)
        }
        XCTAssertEqual(restore(large, [main, other]), large)
        XCTAssertEqual(restore(large, [main]), main, "拔掉外接屏后应利用本屏可用区域")
        XCTAssertEqual(restore(main, [main]), main, "还原铺满桌面的窗口不能扣掉额外边距")
        XCTAssertEqual(restore(nil, [main]).size, BrowserController.openingSize)
    }

    @MainActor
    func testReopenRemembersLastNormalFrameWithoutSavingFullScreenTransition() throws {
        let key = "PhotoBrowser.WindowFrame"
        let defaults = BrowserStorage.defaults
        let previous = defaults.object(forKey: key)
        defer { defaults.set(previous, forKey: key) }
        let browser = BrowserController()
        browser.showWindow(nil)
        let window = try XCTUnwrap(browser.window)
        defer { window.orderOut(nil) }
        let visible = try XCTUnwrap(window.screen).visibleFrame
        let ordinary = visible.insetBy(dx: 20, dy: 20)
        window.setFrame(visible, display: true)
        window.setFrame(ordinary, display: true)
        XCTAssertTrue(spin { defaults.string(forKey: key).map(NSRectFromString) == ordinary })
        browser.windowWillEnterFullScreen(Notification(name: NSWindow.willEnterFullScreenNotification, object: window))
        window.setFrame(visible, display: true)
        browser.showWindow(nil)
        XCTAssertEqual(window.frame, visible)
        XCTAssertEqual(defaults.string(forKey: key).map(NSRectFromString), ordinary)
        window.orderOut(nil)
        let reopened = BrowserController()
        reopened.showWindow(nil)
        defer { reopened.window?.orderOut(nil) }
        XCTAssertEqual(reopened.window?.frame, ordinary)
    }

    func testDetailHasOneBackActionAndReusesUnchangedBrowserToolbar() throws {
        let browser = try populatedWindow()
        let window = try XCTUnwrap(browser.window)
        defer { window.orderOut(nil) }
        let original = try XCTUnwrap(window.toolbar)
        let originalFrame = window.frame
        let selected = try XCTUnwrap(browser.session.current)
        let style = window.styleMask
        browser.session.mergeMetadata(PhotoMetadata(date: "2024:12:31 23:59:57"), for: selected)
        browser.activateItem(selected)
        window.layoutIfNeeded()
        let toolbar = try XCTUnwrap(window.toolbar)
        let ids = toolbar.items.map(\.itemIdentifier)
        XCTAssertFalse(toolbar === original)
        XCTAssertEqual(ids.filter { $0 == .navigationBack }.count, 1)
        for id: NSToolbarItem.Identifier in [.navigationForward, .photoSearch, .viewMode, .contentFilter, .gridStyle, .sortOrder] {
            XCTAssertFalse(ids.contains(id), "目录控件不能出现在大图里 \(id)")
        }
        for id: NSToolbarItem.Identifier in [.zoomLevel, .detailTitle, .photoInfo] {
            XCTAssertTrue(ids.contains(id))
        }
        XCTAssertEqual(browser.detailTitleForTesting.filename.stringValue, selected.name)
        XCTAssertTrue(browser.detailTitleForTesting.details.stringValue.contains("2024-12-31 23:59:57"))
        XCTAssertTrue(browser.detailTitleForTesting.details.stringValue.contains("\(browser.index + 1) / \(browser.files.count)"))
        XCTAssertTrue(browser.statusBarForTesting.isHidden)
        XCTAssertTrue(browser.gridController.thumbnails.isPausedForTesting)
        XCTAssertEqual(window.styleMask, style)
        browser.step(1)
        XCTAssertEqual(browser.detailTitleForTesting.filename.stringValue, browser.session.current?.name)
        XCTAssertFalse(browser.detailTitleForTesting.details.stringValue.contains("23:59:57"))
        browser.goBack()
        XCTAssertTrue(window.toolbar === original)
        XCTAssertEqual(window.styleMask, style)
        XCTAssertEqual(window.frame, originalFrame)
        XCTAssertFalse(browser.statusBarForTesting.isHidden)
        XCTAssertEqual(window.title, self.library.lastPathComponent)
    }

    func testSquarePhotoOpensFromCropAndReversesFromItsPresentation() throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        let browser = try populatedWindow()
        let window = try XCTUnwrap(browser.window)
        defer { window.orderOut(nil) }
        let grid = browser.gridController
        grid.setStyle(.square)
        let index = browser.index
        let host = browser.contentHostForTesting
        XCTAssertTrue(spin { !grid.isTransitioning && grid.transitionSource(at: index, in: host) != nil })
        let item = try XCTUnwrap(browser.session.current)
        let start = try XCTUnwrap(grid.transitionSource(at: index, in: host))
        let original = try XCTUnwrap(grid.collection.item(at: IndexPath(item: index, section: 0)))
        let neighbor = try XCTUnwrap(grid.collection.item(at: IndexPath(item: index + 1, section: 0)))
        let offset = grid.collection.visibleRect.origin
        browser.openSelection()
        let effect = try XCTUnwrap(browser.detailTransitionForTesting)
        XCTAssertTrue(effect.opening)
        XCTAssertEqual(effect.itemURL, item.url)
        CATransaction.flush()
        var mid: BrowserTransitionSource?
        XCTAssertTrue(spin(seconds: 0.5) {
            let sampled = effect.current.source
            if sampled.frame.width > start.frame.width + 2 && sampled.frame.width < browser.canvas.bounds.width - 1 {
                mid = sampled
            }
            return mid != nil
        })
        let inFlight = try XCTUnwrap(mid)
        XCTAssertEqual(original.view.alphaValue, 0)
        XCTAssertEqual(neighbor.view.alphaValue, 1)
        XCTAssertEqual(original.view.layer?.presentation()?.opacity, 0)
        XCTAssertGreaterThanOrEqual(inFlight.imageFrame.width + 1, inFlight.frame.width)
        XCTAssertEqual(grid.collection.visibleRect.origin, offset)
        browser.goBack()
        let closing = try XCTUnwrap(browser.detailTransitionForTesting)
        XCTAssertFalse(closing.opening)
        XCTAssertEqual(original.view.alphaValue, 0)
        XCTAssertNil(effect.superview)
        XCTAssertEqual(closing.current.source.frame.midX, inFlight.frame.midX, accuracy: 40)
        XCTAssertTrue(spin { browser.detailTransitionForTesting == nil })
        XCTAssertNil(closing.superview)
        XCTAssertEqual(original.view.alphaValue, 1)
        XCTAssertEqual(grid.collection.visibleRect.origin, offset)
        XCTAssertFalse(grid.view.isHidden)
        XCTAssertEqual(browser.session.currentURL, item.url)
    }

    @MainActor
    func testListHidesOnlyTheTransitioningThumbnailAndRestoresItOnPaging() throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        let browser = try populatedWindow()
        defer { browser.window?.orderOut(nil) }
        browser.switchMode(.list)
        let list = browser.listController, table = list.table, row = browser.index
        browser.window?.layoutIfNeeded()
        XCTAssertTrue(spin { list.transitionSource(at: row, in: table) != nil })
        let column = table.column(withIdentifier: NSUserInterfaceItemIdentifier("\(SortKey.name.rawValue)"))
        let cell = try XCTUnwrap(table.view(atColumn: column, row: row, makeIfNecessary: false) as? NSTableCellView)
        let icon = try XCTUnwrap(cell.subviews.compactMap { $0 as? NSImageView }.first { !$0.isHidden })
        browser.openSelection()
        XCTAssertNotNil(browser.detailTransitionForTesting)
        XCTAssertEqual(icon.alphaValue, 0)
        XCTAssertEqual(cell.textField?.alphaValue, 1)
        browser.step(1)
        XCTAssertNil(browser.detailTransitionForTesting)
        XCTAssertEqual(icon.alphaValue, 1)
        browser.goBack()
        XCTAssertTrue(spin { browser.detailTransitionForTesting == nil })
        XCTAssertEqual(icon.alphaValue, 1)
    }

    func testKeyboardEndpointsRevealSelectionInBothBrowsers() throws {
        let source = library.appendingPathComponent("Photo1.jpg")
        for i in 13...96 {
            try fm.copyItem(at: source, to: library.appendingPathComponent("Photo\(i).jpg"))
        }
        let browser = try populatedWindow()
        let window = try XCTUnwrap(browser.window)
        defer { window.orderOut(nil) }
        for mode in ViewMode.browsingModes {
            browser.switchMode(mode)
            for key: UInt16 in [119, 115] {
                let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                    modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                    characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: key))
                NSApp.sendEvent(event)
                window.layoutIfNeeded()
                let items = browser.session.items
                let expected = key == 119 ? items.lastIndex(where: \.isDisplayable) : items.firstIndex(where: \.isDisplayable)
                XCTAssertEqual(browser.session.selection.first, expected)
                let index = try XCTUnwrap(expected)
                if mode == .grid {
                    XCTAssertTrue(browser.gridController.visibleIndexesForTesting.contains(index))
                } else {
                    let table = browser.listController.table
                    XCTAssertTrue(table.rows(in: table.visibleRect).contains(index), "row \(index) frame \(table.rect(ofRow: index)) viewport \(table.visibleRect)")
                }
            }
        }
    }

    func testImmediatePageChangeAndFolderChangeCannotLeaveAnOverlay() throws {
        let browser = try populatedWindow()
        defer { browser.window?.orderOut(nil) }
        browser.openSelection()
        browser.step(1)
        let current = try XCTUnwrap(browser.session.current)
        XCTAssertTrue(spin { browser.canvas.displayedURL == current.url })
        XCTAssertNil(browser.detailTransitionForTesting)
        XCTAssertEqual(browser.singleControllerForTesting.view.alphaValue, 1)
        browser.goBack()
        browser.openSelection()
        browser.open(root)
        XCTAssertTrue(spin { !browser.scanning })
        XCTAssertNil(browser.detailTransitionForTesting)
        XCTAssertTrue(browser.gridControllerIsVisible)
        XCTAssertFalse(browser.gridController.view.isHidden)
        XCTAssertTrue(browser.gridController.collection.visibleItems().allSatisfy { $0.view.alphaValue == 1 })
        XCTAssertTrue(browser.contentHostForTesting.subviews.filter { $0 is DetailTransition }.isEmpty)
    }
}
