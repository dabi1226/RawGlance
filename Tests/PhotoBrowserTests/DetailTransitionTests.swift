import AppKit
import XCTest
@testable import PhotoBrowser
@testable import PhotoBrowserCore

final class DetailTransitionTests: WallTestCase {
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
        XCTAssertGreaterThanOrEqual(inFlight.imageFrame.width + 1, inFlight.frame.width)
        XCTAssertEqual(grid.collection.visibleRect.origin, offset)
        browser.goBack()
        let closing = try XCTUnwrap(browser.detailTransitionForTesting)
        XCTAssertFalse(closing.opening)
        XCTAssertNil(effect.superview)
        XCTAssertEqual(closing.current.source.frame.midX, inFlight.frame.midX, accuracy: 40)
        XCTAssertTrue(spin { browser.detailTransitionForTesting == nil })
        XCTAssertNil(closing.superview)
        XCTAssertEqual(grid.collection.visibleRect.origin, offset)
        XCTAssertFalse(grid.view.isHidden)
        XCTAssertEqual(browser.session.currentURL, item.url)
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
        XCTAssertTrue(browser.contentHostForTesting.subviews.filter { $0 is DetailTransition }.isEmpty)
    }
}
