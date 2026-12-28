import XCTest
import AppKit
@testable import PhotoBrowser

/// 缩略图墙的框选：拖动时显示候选项目的描边，松手提交选择。
///
/// 用户 2026-09-15 报告（RAW/2025，46 个日期目录）：**从左上角第一格滑一下，整屏全被选中；
/// 从别处滑又谁都选不上**。原因是每格报出来的照片轮廓用的是格子自己的坐标系——每格都是从自己
/// 左上角量起的 0…格子边长，而框选的矩形在集合视图坐标里。整面墙的轮廓于是全叠在原点附近：
/// 左上角一拖就盖住所有格，下半屏一拖谁都盖不住。轮廓必须和框选矩形落在同一套坐标里。
final class GridMarqueeTests: WallTestCase {

    private func makeWall(width: CGFloat = 1200, height: CGFloat = 800) throws -> (BrowserController, NSWindow) {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        window.setFrame(NSRect(x: 0, y: 0, width: width, height: height), display: false)
        window.makeKeyAndOrderFront(nil)
        browser.switchMode(.grid)
        browser.open(library)
        XCTAssertTrue(spin(seconds: 20) { !browser.scanning && browser.session.items.count >= 12 },
                      "墙要先枚举出条目")
        window.layoutIfNeeded()
        XCTAssertTrue(spin(seconds: 20) { browser.gridController.cellIndicesForTesting.count >= 5 },
                      "墙要先建出格子")
        window.layoutIfNeeded()
        return (browser, window)
    }

    private func wallLayout(_ browser: BrowserController) throws -> GridLayout {
        try XCTUnwrap(browser.gridController.collection.collectionViewLayout as? GridLayout)
    }

    private func makeLongWall() throws -> (BrowserController, NSWindow) {
        for i in 1...120 {
            try fm.copyItem(at: library.appendingPathComponent("Photo1.jpg"),
                            to: library.appendingPathComponent("Row\(i).jpg"))
        }
        let (browser, window) = try makeWall(width: 970, height: 665)
        browser.gridController.collection.startFileDrag = { _, _, _, _ in XCTFail("留白起拖不能交给系统拖放") }
        return (browser, window)
    }

    /// 真实事件路径：留白上 mouseDown → 拖动 → 松手，框内判定由 `NavigableCollectionView` 自己走。
    private func marquee(_ collection: NavigableCollectionView, window: NSWindow,
                         from start: NSPoint, through positions: [NSPoint],
                         flags: NSEvent.ModifierFlags = [], afterDrag: ((Int) -> Void)? = nil,
                         file: StaticString = #filePath, line: UInt = #line) {
        func mouse(_ type: NSEvent.EventType, _ point: NSPoint) {
            guard let event = NSEvent.mouseEvent(with: type, location: collection.convert(point, to: nil),
                                                 modifierFlags: flags, timestamp: 0,
                                                 windowNumber: window.windowNumber, context: nil,
                                                 eventNumber: 0, clickCount: 1, pressure: 1) else {
                return XCTFail("合成 \(type.rawValue) 事件失败", file: file, line: line)
            }
            switch type {
            case .leftMouseDown: collection.mouseDown(with: event)
            case .leftMouseDragged: collection.mouseDragged(with: event)
            default: collection.mouseUp(with: event)
            }
        }
        // 起点必须落在留白上：点在照片上会走点选/拖文件那条路，框选根本不会开始。
        XCTAssertNil(collection.photoHitTest?(start), "框选起点 \(start) 落在了照片上", file: file, line: line)
        mouse(.leftMouseDown, start)
        for (step, position) in positions.enumerated() {
            mouse(.leftMouseDragged, position)
            afterDrag?(step)
        }
        mouse(.leftMouseUp, positions.last ?? start)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    }

    /// 按版面算：矩形盖住了哪些格子。
    private func tiles(_ layout: GridLayout, coveredBy rect: CGRect, count: Int) -> [Int] {
        (0..<count).filter { index in
            layout.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame.intersects(rect) == true
        }
    }

    /// 每一格报出来的照片轮廓都要落在**它自己那一格**的版面矩形里。
    ///
    /// 用 `view.convert`（格子自己的坐标）时每格都是 `(0, 0, 边长, 边长)`，这条断言把所有格子
    /// 一起钉住：任何一格跑到别处，说明两边不是同一套坐标。
    func testPhotoOutlineIsReportedInWallCoordinates() throws {
        let (browser, window) = try makeWall()
        defer { window.orderOut(nil) }
        let collection = browser.gridController.collection
        let layout = try wallLayout(browser)
        let cells = collection.visibleItems().compactMap { item -> (Int, MediaGridItem)? in
            guard let cell = item as? MediaGridItem, let path = collection.indexPath(for: cell) else { return nil }
            return (path.item, cell)
        }
        XCTAssertGreaterThanOrEqual(cells.count, 5, "墙上要有可见的格子")
        for (index, cell) in cells {
            let tile = try XCTUnwrap(layout.layoutAttributesForItem(at: IndexPath(item: index, section: 0))).frame
            XCTAssertTrue(tile.insetBy(dx: -0.5, dy: -0.5).contains(cell.photoFrameInCollection),
                          "第 \(index) 格报出的照片轮廓 \(cell.photoFrameInCollection) 必须在自己这一格 \(tile) 里，"
                          + "否则框选是拿格子内坐标和整面墙的矩形在比")
        }
    }

    /// 用户报告的场景：从左上角第一格**左侧的留白**起框，斜着拖过第一格的一半——只该选中第一格。
    ///
    /// 旧实现这里会选中整屏（每格的轮廓都在自己坐标系的 (0,0) 附近，正好被左上角的矩形压住）。
    func testMarqueeFromTopLeftWhiteSpaceTakesOnlyTheFirstTile() throws {
        let (browser, window) = try makeWall()
        defer { window.orderOut(nil) }
        let collection = browser.gridController.collection
        let layout = try wallLayout(browser)
        let gap = layout.gap, area = layout.photoArea
        browser.gridController.scrollToOffsetForTesting(0)
        window.layoutIfNeeded()

        let start = NSPoint(x: gap / 2, y: gap + area * 0.25)
        let end = NSPoint(x: gap + area * 0.5, y: gap + area * 0.5)
        let rect = CGRect(x: start.x, y: start.y, width: end.x - start.x, height: end.y - start.y)
        XCTAssertEqual(tiles(layout, coveredBy: rect, count: browser.session.items.count), [0],
                       "这个矩形按版面只盖住第一格")
        XCTAssertNotNil(collection.item(at: IndexPath(item: 0, section: 0)), "第一格要在屏上")

        marquee(collection, window: window, from: start, through: [end])
        XCTAssertEqual(browser.session.selection, IndexSet(integer: 0),
                       "左上角留白起框只该选中第一格，实际 \(browser.session.selection.count) 项")
    }

    /// 同一个手势挪到中间几行：矩形盖住哪几格就选中哪几格。旧实现这里是 0 项——"选别的都无效"。
    func testMarqueeLowerDownTakesTheTilesItCoversAndReplacesTheSelection() throws {
        let (browser, window) = try makeWall()
        defer { window.orderOut(nil) }
        let collection = browser.gridController.collection
        let layout = try wallLayout(browser)
        let gap = layout.gap, area = layout.photoArea
        let row = 2
        let target = row * layout.columns
        XCTAssertTrue(spin(seconds: 5) { collection.item(at: IndexPath(item: target, section: 0)) != nil },
                      "第 \(row) 行的格子要在屏上（本轮共 \(browser.session.items.count) 项）")
        browser.gridController.scrollToOffsetForTesting(0)
        browser.session.setSelection(IndexSet(integer: 0))
        window.layoutIfNeeded()

        let rowTop = layout.sectionInset.top + CGFloat(row) * layout.pitchY
        let start = NSPoint(x: gap / 2, y: rowTop - gap)
        let end = NSPoint(x: gap + area * 0.5, y: rowTop + area * 0.5)
        let rect = CGRect(x: start.x, y: start.y, width: end.x - start.x, height: end.y - start.y)
        XCTAssertEqual(tiles(layout, coveredBy: rect, count: browser.session.items.count), [target],
                       "这个矩形按版面只盖住第 \(target) 格")

        let cell = try XCTUnwrap(collection.item(at: IndexPath(item: target, section: 0)) as? MediaGridItem)
        marquee(collection, window: window, from: start, through: [end, start, end]) { step in
            XCTAssertEqual(cell.selectionBorderWidthForTesting, step == 1 ? 0 : 3,
                           "鼠标松开前，进入、离开、再进入框时，实际描边应该随之变化")
            XCTAssertEqual(browser.session.selection, IndexSet(integer: 0), "拖动过程中只预览选区")
        }
        XCTAssertEqual(browser.session.selection, IndexSet(integer: target),
                       "矩形盖住哪几格就选哪几格，并且默认替换掉旧选择，实际 \(browser.session.selection)")
    }

    func testCommandDragTogglesAgainstTheStartingSelection() throws {
        let (browser, window) = try makeWall()
        defer { window.orderOut(nil) }
        let collection = browser.gridController.collection
        let layout = try wallLayout(browser)
        let cell = try XCTUnwrap(collection.item(at: IndexPath(item: 0, section: 0)) as? MediaGridItem)
        browser.session.setSelection([0])
        let frame = cell.photoFrameInCollection
        let start = NSPoint(x: layout.gap / 2, y: frame.minY + frame.height / 4)
        let end = NSPoint(x: frame.midX, y: frame.midY)

        marquee(collection, window: window, from: start, through: [end, end, start, end], flags: .command) { step in
            XCTAssertEqual(cell.selectionBorderWidthForTesting, step == 2 ? 3 : 0,
                           "⌘ 反选应以起拖选择为准，拖动事件本身不能反复翻转同一张")
        }
        XCTAssertTrue(browser.session.selection.isEmpty)
    }

    func testScrollAcrossRecycledRowsAndReverseBeforeCommitting() throws {
        let (browser, window) = try makeLongWall()
        defer { window.orderOut(nil) }
        let grid = browser.gridController, collection = grid.collection
        let layout = try wallLayout(browser)
        let original: IndexSet = [0, 77]
        browser.session.setSelection(original)
        let start = NSPoint(x: layout.sectionInset.left / 2, y: layout.photoArea * 0.3 + layout.sectionInset.top)
        func end(row: Int) -> NSPoint {
            NSPoint(x: collection.bounds.width - start.x, y: layout.photoAreaFrame(at: row * layout.columns).midY)
        }
        marquee(collection, window: window, from: start, through: [end(row: 1), end(row: 14), end(row: 9)],
                flags: .command) { step in
            XCTAssertEqual(browser.session.selection, original)
            if step < 2 {
                grid.scrollToOffsetForTesting(layout.pitchY * (step == 0 ? 13 : 8))
                window.layoutIfNeeded()
            }
            XCTAssertTrue(self.spin(seconds: 1) {
                collection.item(at: IndexPath(item: 0, section: 0)) == nil
            }, "起点应已被回收")
        }
        XCTAssertEqual(browser.session.selection,
                       original.symmetricDifference(IndexSet(integersIn: 0..<(10 * layout.columns))))
    }

    @MainActor
    func testStationaryEdgeScrollStopsOnEscapeAndFocusLoss() throws {
        let (browser, window) = try makeLongWall()
        defer { window.orderOut(nil) }
        let collection = browser.gridController.collection
        let layout = try wallLayout(browser)
        let scroll = try XCTUnwrap(collection.enclosingScrollView)
        let clip = scroll.contentView
        browser.session.setSelection([1])
        for cancelByFocus in [false, true] {
            let visible = BrowserTransitionSource.viewport(of: scroll, in: collection)
            let start = NSPoint(x: layout.sectionInset.left / 2, y: visible.midY)
            let end = NSPoint(x: visible.midX, y: visible.maxY + 60)
            let y = clip.bounds.minY
            marquee(collection, window: window, from: start, through: [end]) { _ in
                XCTAssertTrue(self.spin(seconds: 1.5) { clip.bounds.minY > y + 150 }, "停在边缘应连续滚动")
                XCTAssertTrue(collection.visibleItems().contains { ($0 as? MediaGridItem)?.marqueeSelected == true })
                XCTAssertEqual(browser.session.selection, [1])
                if cancelByFocus { window.makeFirstResponder(nil) } else { collection.cancelOperation(nil) }
                XCTAssertFalse(collection.isTrackingGesture)
                let stopped = clip.bounds.minY
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                XCTAssertEqual(clip.bounds.minY, stopped, accuracy: 0.5)
                XCTAssertFalse(collection.visibleItems().contains { ($0 as? MediaGridItem)?.marqueeSelected != nil })
            }
            XCTAssertEqual(browser.session.selection, [1], "取消后到达的 mouseUp 不能覆盖原选择")
        }
    }
}
