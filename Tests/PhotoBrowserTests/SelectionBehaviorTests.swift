import XCTest
import AppKit
@testable import PhotoBrowser
@testable import PhotoBrowserCore

final class SelectionBehaviorTests: WallTestCase {
    func testOpeningMixedAndFolderOnlyDirectoriesNeverTargetsAnItem() throws {
        let onlyFolders = root.appendingPathComponent("Folders", isDirectory: true)
        for name in ["#recycle", "2024", "2025", "2026"] {
            try fm.createDirectory(at: onlyFolders.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let browser = BrowserController()
        browser.showWindow(nil)
        defer { browser.window?.orderOut(nil) }
        let session = browser.session
        for mode in [ViewMode.list, .grid] {
            browser.switchMode(mode)
            for directory in [library!, onlyFolders, library!, onlyFolders] {
                browser.open(directory)
                XCTAssertTrue(spin { !browser.scanning && !session.items.isEmpty })
                browser.window?.layoutIfNeeded()
                XCTAssertNil(session.current)
                XCTAssertTrue(session.selection.isEmpty)
                XCTAssertTrue(browser.deletionTargets.isEmpty)
                XCTAssertTrue(browser.selectionLabelText.isEmpty)
                if mode == .list {
                    XCTAssertEqual(browser.listController.table.selectedRow, -1)
                } else {
                    XCTAssertTrue(browser.gridController.collection.selectionIndexPaths.isEmpty)
                }
                session.select(index: 0)
                XCTAssertEqual(browser.deletionTargets, [session.items[0].url])
            }
        }
    }

    func testFiltersRefreshAndTypedNavigationRespectExplicitDeselection() throws {
        let session = BrowserSession()
        session.load(library)
        XCTAssertTrue(spin { !session.isLoading })
        XCTAssertFalse(session.items.isEmpty)
        session.selectFirst()
        let name = try XCTUnwrap(session.current?.name)
        session.ascending.toggle()
        session.refresh(trustingCache: false, forceRescan: true)
        XCTAssertTrue(spin { !session.isLoading })
        XCTAssertEqual(session.current?.name, name)
        session.searchText = "Photo11.jpg"
        XCTAssertFalse(session.items.isEmpty)
        XCTAssertTrue(session.selection.isEmpty)
        session.searchText = ""
        session.selectFirst()
        session.clearSelection()
        session.selectedExtensions = ["jpg"]
        session.selectedExtensions = []
        session.refresh(trustingCache: false, forceRescan: true)
        XCTAssertTrue(spin { !session.isLoading })
        XCTAssertTrue(session.selection.isEmpty)
        session.selectFirst()
        var done = false
        session.loadAddress(root) { result in
            if case .failure(let error) = result { XCTFail(String(describing: error)) }
            done = true
        }
        XCTAssertTrue(spin { done })
        XCTAssertEqual(session.directory?.path, root.path)
        XCTAssertFalse(session.items.isEmpty)
        XCTAssertTrue(session.selection.isEmpty)
        session.forget([try XCTUnwrap(session.items.first?.url)])
        XCTAssertTrue(session.selection.isEmpty)
    }

    func testRepeatedPhotoDragsUseTheSameTileAndNeverBecomeMarquee() throws {
        let browser = BrowserController()
        browser.showWindow(nil)
        let window = try XCTUnwrap(browser.window)
        defer { window.orderOut(nil) }
        browser.open(library)
        let wall = browser.gridController
        let collection = wall.collection
        XCTAssertTrue(spin { !browser.scanning && browser.files.count > 2 })
        window.makeKeyAndOrderFront(nil)
        window.layoutIfNeeded()
        let index = try XCTUnwrap(browser.session.items.firstIndex { $0.isPhoto })
        let path = IndexPath(item: index, section: 0)
        XCTAssertTrue(spin { wall.transitionSource(at: index, in: collection) != nil })
        let cell = try XCTUnwrap(collection.item(at: path) as? MediaGridItem)
        let frame = cell.photoFrameInCollection
        let point = NSPoint(x: frame.midX, y: frame.midY)
        let target = NSPoint(x: point.x + frame.width * 1.2, y: point.y + 41)
        let origin = collection.visibleRect.origin
        func send(_ type: NSEvent.EventType, _ location: NSPoint, clicks: Int = 1) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: collection.convert(location, to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: clicks, pressure: 1))
            switch type {
            case .leftMouseDown: collection.mouseDown(with: event)
            case .leftMouseDragged: collection.mouseDragged(with: event)
            default: collection.mouseUp(with: event)
            }
        }
        var captured: [[String]] = []
        collection.startFileDrag = { view, items, _, source in
            XCTAssertFalse(source === view, "The file drag must not use collection reordering")
            captured.append(items.compactMap { ($0.item as? NSPasteboardItem)?.string(forType: .fileURL) })
        }
        let url = browser.files[index]
        for pass in 1...3 {
            XCTAssertEqual(collection.photoHitTest?(point), index)
            try send(.leftMouseDown, point)
            try send(.leftMouseDragged, target)
            // A drag session can consume the release without forwarding it to the document.
            if pass != 1 { try send(.leftMouseUp, target) }
            XCTAssertEqual(captured.count, pass)
            XCTAssertEqual(captured.last, [url.absoluteString])
            XCTAssertEqual(browser.session.selection, IndexSet(integer: index))
            XCTAssertFalse(cell.view.isHidden)
            XCTAssertEqual(cell.view.alphaValue, 1)
            XCTAssertTrue(collection.item(at: path) === cell)
            XCTAssertEqual(cell.photoFrameInCollection, frame)
            XCTAssertEqual(collection.visibleRect.origin, origin)
            XCTAssertNil(cell.marqueeSelected)
        }
        let group = IndexSet([index, index + 1])
        browser.session.setSelection(group)
        try send(.leftMouseDown, point)
        try send(.leftMouseDragged, target)
        try send(.leftMouseUp, target)
        XCTAssertEqual(captured.last, group.map { browser.files[$0].absoluteString })
        XCTAssertEqual(browser.session.selection, group)
        try send(.leftMouseDown, point)
        try send(.leftMouseUp, point)
        XCTAssertEqual(browser.session.selection, IndexSet(integer: index))
    }
}
