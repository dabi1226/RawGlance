import AppKit
import XCTest
@testable import PhotoBrowser

/// Exercise NSTableView's actual row geometry rather than assuming a fixed pitch.
final class ListDragSelectionTests: WallTestCase {
    @MainActor
    private func makeList(count: Int = 6) throws -> BrowserController {
        let folder = root.appendingPathComponent("Rows", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        for n in 0..<count {
            try fm.createDirectory(at: folder.appendingPathComponent("Day\(n)", isDirectory: true),
                                   withIntermediateDirectories: false)
        }
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        browser.showWindow(nil)
        window.setContentSize(NSSize(width: 1150, height: 640))
        window.makeKeyAndOrderFront(nil)
        browser.switchMode(.list)
        browser.open(folder)
        let table = browser.listController.table
        XCTAssertTrue(spin { !browser.scanning && table.numberOfRows == count })
        window.layoutIfNeeded()
        return browser
    }

    @MainActor
    private func mouse(_ type: NSEvent.EventType, in table: FinderListTableView, y: CGFloat,
                       flags: NSEvent.ModifierFlags = []) throws {
        let window = try XCTUnwrap(table.window)
        let point = table.convert(NSPoint(x: table.bounds.midX, y: y), to: nil)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags,
                                                     timestamp: 1, windowNumber: window.windowNumber,
                                                     context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        switch type {
        case .leftMouseDown: table.mouseDown(with: event)
        case .leftMouseDragged: table.mouseDragged(with: event)
        default: table.mouseUp(with: event)
        }
    }

    @MainActor
    func testBlankDragPreviewsLastRowsAndCommitsOnlyOnRelease() throws {
        let browser = try makeList()
        defer { browser.window?.orderOut(nil) }
        let table = browser.listController.table
        let last = table.rect(ofRow: 5)
        let blank = last.maxY + 24
        let scroll = try XCTUnwrap(table.enclosingScrollView)
        let point = table.convert(NSPoint(x: table.bounds.midX, y: blank), to: scroll.superview)
        let hit = try XCTUnwrap(scroll.hitTest(point))
        XCTAssertTrue(hit === table || hit.isDescendant(of: table), "末行下方留白必须能收到鼠标事件")
        XCTAssertFalse(table.verticalMotionCanBeginDrag)
        browser.session.select(index: 1)
        try mouse(.leftMouseDown, in: table, y: blank)
        try mouse(.leftMouseDragged, in: table, y: last.midY)
        XCTAssertEqual(table.selectedRowIndexes, [5])
        try mouse(.leftMouseDragged, in: table, y: table.rect(ofRow: 2).midY)
        XCTAssertEqual(table.selectedRowIndexes, IndexSet(integersIn: 2..<6))
        XCTAssertEqual(browser.session.selection, [1], "拖动中不应逐行重新读取信息栏")
        try mouse(.leftMouseDragged, in: table, y: table.rect(ofRow: 4).midY)
        XCTAssertEqual(table.selectedRowIndexes, [4, 5])
        try mouse(.leftMouseUp, in: table, y: table.rect(ofRow: 4).midY)
        XCTAssertEqual(browser.session.selection, [4, 5])
        XCTAssertFalse(table.isSelectingFromBlank)
        try mouse(.leftMouseDown, in: table, y: blank)
        try mouse(.leftMouseUp, in: table, y: blank)
        XCTAssertTrue(browser.session.selection.isEmpty)
        XCTAssertTrue(table.selectedRowIndexes.isEmpty)
    }

    @MainActor
    func testReversalCommandAndShiftAlwaysUseTheOriginalSelection() throws {
        let browser = try makeList()
        defer { browser.window?.orderOut(nil) }
        let table = browser.listController.table
        let blank = table.rect(ofRow: 5).maxY + 30
        let target = table.rect(ofRow: 3).midY
        let base = IndexSet([1, 4])
        let cases: [(NSEvent.ModifierFlags, IndexSet)] = [
            ([], [3, 4, 5]), (.command, [1, 3, 5]), (.shift, [1, 3, 4, 5])
        ]
        for (flags, expected) in cases {
            browser.session.setSelection(base)
            try mouse(.leftMouseDown, in: table, y: blank, flags: flags)
            try mouse(.leftMouseDragged, in: table, y: target)
            try mouse(.leftMouseDragged, in: table, y: target + 1)
            XCTAssertEqual(table.selectedRowIndexes, expected)
            try mouse(.leftMouseDragged, in: table, y: blank)
            XCTAssertEqual(table.selectedRowIndexes, base)
            try mouse(.leftMouseDragged, in: table, y: target)
            try mouse(.leftMouseUp, in: table, y: target)
            XCTAssertEqual(browser.session.selection, expected)
        }
    }

    @MainActor
    func testEscapeLosingFocusAndChangingDirectoryCancelThePreview() throws {
        let browser = try makeList()
        let window = try XCTUnwrap(browser.window)
        defer { window.orderOut(nil) }
        let table = browser.listController.table
        let blank = table.rect(ofRow: 5).maxY + 24
        let target = table.rect(ofRow: 3).midY
        browser.session.select(index: 1)
        for step in 0...2 {
            try mouse(.leftMouseDown, in: table, y: blank)
            try mouse(.leftMouseDragged, in: table, y: target)
            XCTAssertEqual(table.selectedRowIndexes, [3, 4, 5])
            switch step {
            case 0:
                let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                    modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                    characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 53))
                NSApp.sendEvent(event)
            case 1:
                NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
            default:
                browser.open(library)
                XCTAssertTrue(spin { !browser.scanning && browser.session.directory == self.library })
            }
            XCTAssertFalse(table.isSelectingFromBlank)
            try mouse(.leftMouseUp, in: table, y: target)
            let retained: IndexSet = step == 2 ? [] : [1]
            XCTAssertEqual(browser.session.selection, retained)
            XCTAssertEqual(table.selectedRowIndexes, retained)
        }
    }

    @MainActor
    func testStationaryPointerAtTopEdgeExtendsDragUntilCancelled() throws {
        let browser = try makeList(count: 80)
        defer { browser.window?.orderOut(nil) }
        let table = browser.listController.table
        let scroll = try XCTUnwrap(table.enclosingScrollView)
        table.scrollRowToVisible(79)
        browser.window?.layoutIfNeeded()
        let start = table.rect(ofRow: 79).maxY + 1
        let edge = BrowserTransitionSource.viewport(of: scroll, in: table).minY + 1
        let origin = scroll.contentView.bounds.minY
        XCTAssertGreaterThan(origin, 100)
        try mouse(.leftMouseDown, in: table, y: start)
        try mouse(.leftMouseDragged, in: table, y: edge)
        let initial = table.selectedRowIndexes.count
        XCTAssertTrue(spin(seconds: 2) {
            table.selectedRowIndexes.count > initial && scroll.contentView.bounds.minY < origin
        })
        XCTAssertTrue(table.cancelBlankSelection())
        let stopped = scroll.contentView.bounds.minY
        RunLoop.main.run(until: Date().addingTimeInterval(0.12))
        XCTAssertEqual(scroll.contentView.bounds.minY, stopped, accuracy: 0.5)
        XCTAssertTrue(table.selectedRowIndexes.isEmpty)
        XCTAssertTrue(browser.session.selection.isEmpty)
    }

    @MainActor
    func testTrackpadScrollUnderStationaryBlankDragUpdatesBeforeRelease() throws {
        let b = try makeList(count: 96)
        defer { b.window?.orderOut(nil) }
        let table = b.listController.table
        let scroll = try XCTUnwrap(table.enclosingScrollView)
        let clip = scroll.contentView
        let original: IndexSet = [1, 80, 94]
        b.session.setSelection(original)
        table.scrollRowToVisible(95)
        b.window?.layoutIfNeeded()
        let start = table.rect(ofRow: 95).maxY + 2
        let y = BrowserTransitionSource.viewport(of: scroll, in: table).midY
        let pointer = table.convert(CGPoint(x: table.bounds.midX, y: y), to: nil)
        try mouse(.leftMouseDown, in: table, y: start, flags: .command)
        try mouse(.leftMouseDragged, in: table, y: y)
        var previous = table.selectedRowIndexes
        for delta in [-196.0, 112.0, -252.0] {
            clip.scroll(to: clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 0, dy: delta)).origin)
            scroll.reflectScrolledClipView(clip)
            b.window?.layoutIfNeeded()
            let row = table.row(at: table.convert(pointer, from: nil))
            let expected = original.symmetricDifference(IndexSet(integersIn: row..<96))
            XCTAssertEqual(table.selectedRowIndexes, expected, "指针不动时也要随文档滚动重算高亮")
            XCTAssertNotEqual(previous, table.selectedRowIndexes)
            XCTAssertEqual(b.session.selection, original)
            previous = table.selectedRowIndexes
        }
        try mouse(.leftMouseUp, in: table, y: table.convert(pointer, from: nil).y)
        XCTAssertEqual(b.session.selection, previous, "松手前看到的高亮必须等于最终提交范围")
        XCTAssertEqual(table.selectedRowIndexes, previous)
    }

    @MainActor
    func testLongListExposesBlankPressAreaWithoutCoveringHeaderOrScroller() throws {
        let b = try makeList(count: 100)
        let w = try XCTUnwrap(b.window)
        defer { w.orderOut(nil) }
        let table = b.listController.table
        let scroll = try XCTUnwrap(table.enclosingScrollView)
        let clip = scroll.contentView
        let header = try XCTUnwrap(table.headerView)
        for forceHorizontal in [false,true] {
            if forceHorizontal { table.tableColumns[1].width = 800 }
            w.layoutIfNeeded()
            let bottom = clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 0, dy: table.frame.height * 2))
            clip.scroll(to: bottom.origin)
            scroll.reflectScrolledClipView(clip)
            w.layoutIfNeeded()
            let last = table.rect(ofRow: table.numberOfRows - 1)
            let below = table.convert(CGPoint(x: last.midX, y: last.maxY), to: scroll)
            let clipArea = clip.convert(clip.bounds, to: scroll)
            let free = scroll.isFlipped ? clipArea.maxY - below.y : below.y - clipArea.minY
            let top = table.convert(CGPoint(x: last.midX, y: last.minY), to: nil)
            let headerInWindow = header.convert(header.bounds, to: nil)
            print("PROBE LIST BLANK",forceHorizontal,free,"clip",clip.bounds,"insets",clip.contentInsets,"last",last)
            XCTAssertGreaterThanOrEqual(free, 20, "长列表滚到底后，真实视口内必须留有足以起拖的空白")
            XCTAssertGreaterThanOrEqual(clip.contentInsets.top, header.bounds.height)
            XCTAssertGreaterThanOrEqual(w.contentLayoutRect.maxY + 1, headerInWindow.maxY)
            XCTAssertTrue(w.contentLayoutRect.contains(top))
            let point = table.convert(CGPoint(x:last.midX, y:last.maxY+10), to:scroll.superview)
            let hit = scroll.hitTest(point)
            XCTAssertTrue(hit === table || hit?.isDescendant(of: table) == true,
                          "按在末行下方应进入框选，不能落在水平滚动条或状态栏上")
            if let bar = scroll.horizontalScroller, !bar.isHidden {
                let center = bar.convert(CGPoint(x: bar.bounds.midX, y: bar.bounds.midY), to: scroll.superview)
                XCTAssertFalse(scroll.hitTest(center) === table)
            }
            let headerPoint = header.convert(CGPoint(x: header.bounds.midX, y: header.bounds.midY), to: scroll.superview)
            XCTAssertFalse(scroll.hitTest(headerPoint) === table)
            XCTAssertEqual(table.numberOfRows,100)
        }
    }
}
