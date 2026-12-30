import XCTest
import AppKit
import ImageIO
import UniformTypeIdentifiers
@testable import PhotoBrowser
@testable import PhotoBrowserCore

/// 布局和滚动过程的回归采样，不代表完整视觉验收。
/// 比例切换只动格子内的图片；缩放档位同步重排并保留同一个浏览锚点。
/// 不能只断言动画结束的位置；先跳动再回原位同样是错误。
final class GridScrollAnchorTests: XCTestCase {

    private let photoCount = 300

    /// 三百张 4:3 的图，够铺出几十行；窗口尺寸照用户截图里的那个来（1121×570）。
    private func makeWall(width: CGFloat = 1121, height: CGFloat = 570) throws -> (BrowserController, NSWindow) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("GridAnchor-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let context = try XCTUnwrap(CGContext(data: nil, width: 400, height: 300, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(NSColor.systemBlue.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
        let image = try XCTUnwrap(context.makeImage())
        for index in 0..<photoCount {
            let url = root.appendingPathComponent("p\(index).jpg")
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL,
                UTType.jpeg.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, image, nil)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
        }

        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        window.setFrame(NSRect(x: 0, y: 0, width: width, height: height), display: false)
        window.makeKeyAndOrderFront(nil)
        addTeardownBlock { window.orderOut(nil) }
        browser.switchMode(.grid)
        browser.open(root)
        let deadline = Date().addingTimeInterval(30)
        while browser.scanning || browser.session.items.count < photoCount, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        window.layoutIfNeeded()
        return (browser, window)
    }

    /// 视口顶部那张照片，以及它相对视口顶部的像素偏移。
    private struct Anchor {
        let index: Int
        let top: CGFloat
    }

    private func anchor(_ grid: MediaGridViewController) throws -> Anchor {
        let clip = try XCTUnwrap(grid.collection.enclosingScrollView?.contentView)
        let offset = clip.bounds.minY
        let visible = grid.visibleIndexesForTesting
        let index = try XCTUnwrap(visible.first, "视口里一张照片都没有，量不出锚点")
        let attribute = try XCTUnwrap(grid.collection.collectionViewLayout?
            .layoutAttributesForItem(at: IndexPath(item: index, section: 0)))
        return Anchor(index: index, top: attribute.frame.minY - offset)
    }

    func testZoomAtTopPreservesTheToolbarInsetThroughout() throws {
        let (browser, window) = try makeWall(width: 1740, height: 920)
        let grid = browser.gridController
        grid.setStyle(.square)
        grid.setZoom(.seven)
        settle(grid)
        let clip = try XCTUnwrap(grid.collection.enclosingScrollView?.contentView)
        XCTAssertGreaterThan(clip.contentInsets.top, 0, "必须在真实透明工具栏下验证，不能用零 inset 的模型")
        clip.scroll(to: NSPoint(x: 0, y: -clip.contentInsets.top))
        let first = try XCTUnwrap(grid.collection.item(at: IndexPath(item: 0, section: 0)))
        let before = first.view.convert(first.view.bounds, to: nil)
        print("TOP inset=\(clip.contentInsets.top) offset=\(clip.bounds.minY) first=\(before) safeTop=\(window.contentLayoutRect.maxY)")
        for zoom in [GridZoom.five, .three, .seven] {
            grid.setZoom(zoom)
            for _ in 0..<20 {
                XCTAssertEqual(clip.bounds.minY, -clip.contentInsets.top, accuracy: 0.5,
                               "顶部是工具栏留白对应的负偏移，不能写死成 0")
                let cell = try XCTUnwrap(grid.collection.item(at: IndexPath(item: 0, section: 0)))
                let frame = cell.view.convert(cell.view.bounds, to: nil)
                let presented = cell.view.layer?.presentation()?.frame ?? cell.view.frame
                XCTAssertGreaterThanOrEqual(presented.minY - clip.bounds.minY, clip.contentInsets.top - 0.5,
                                             "缩放的中间帧也不能穿进工具栏")
                XCTAssertLessThanOrEqual(frame.maxY, window.contentLayoutRect.maxY + 0.5,
                                         "第一排不能伸到工具栏下面")
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }
    }

    func testSelectedPhotoStaysInsideUsableViewportDuringZoomAndSelectionChanges() throws {
        let (browser, _) = try makeWall()
        let grid = browser.gridController
        grid.setZoom(.nine); settle(grid)
        let clip = try XCTUnwrap(grid.collection.enclosingScrollView?.contentView)
        // 顶部选中第三排的照片，放大后原来的“保持顶部”策略会把它推出屏幕。
        for selected in [20, 19] {
            browser.session.setSelection(IndexSet(integer: selected))
            grid.reload()
            for zoom in [GridZoom.seven, .five, .three, .five, .nine] {
                grid.setZoom(zoom)
                for _ in 0..<16 {
                    let cell = try XCTUnwrap(grid.collection.item(at: IndexPath(item: selected, section: 0)))
                    let shown = cell.view.layer?.presentation()?.frame ?? cell.view.frame
                    XCTAssertGreaterThanOrEqual(shown.minY - clip.bounds.minY, clip.contentInsets.top - 1)
                    XCTAssertLessThanOrEqual(shown.maxY - clip.bounds.minY,
                                             clip.bounds.height - clip.contentInsets.bottom + 1)
                    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                }
            }
        }
        // 选择还在，但用户滚到别处后，缩放不能跳回选择。
        scroll(grid, to: 3000)
        let before = try anchor(grid)
        grid.setZoom(.seven); settle(grid)
        let frame = try XCTUnwrap(grid.collection.collectionViewLayout?
            .layoutAttributesForItem(at: IndexPath(item: before.index, section: 0))).frame
        XCTAssertEqual(frame.minY - clip.bounds.minY, before.top, accuracy: 1)
    }

    @MainActor
    func testMultiSelectionZoomAndShiftFollowLastClickedFileAcrossEditsAndInsertions() throws {
        let (browser, window) = try makeWall()
        let grid = browser.gridController, session = browser.session
        let collection = grid.collection
        let scroll = try XCTUnwrap(collection.enclosingScrollView)
        grid.setZoom(.nine)
        settle(grid)
        let latest = session.items[20].url, edited = session.items[45].url
        _ = collection.onClick?(0, [])
        _ = collection.onClick?(20, .command)
        XCTAssertEqual(session.selection, [0, 20])
        for insert in [false, true] {
            if insert {
                let first = edited.deletingLastPathComponent().appendingPathComponent("AAA.jpg")
                try FileManager.default.copyItem(at: edited, to: first)
            } else {
                let writer = try FileHandle(forWritingTo: edited)
                try writer.seekToEnd()
                try writer.write(contentsOf: Data([1]))
                try writer.close()
            }
            browser.reloadFolder()
            XCTAssertTrue(wait { !session.isLoading })
            let row = try XCTUnwrap(session.index(of: latest))
            XCTAssertEqual(row, insert ? 21 : 20)
            XCTAssertTrue(session.selection.contains(row))
            grid.setZoom(.three)
            for _ in 0..<14 {
                let cell = try XCTUnwrap(collection.item(at: IndexPath(item: row, section: 0)) as? MediaGridItem)
                let shown = cell.view.layer?.presentation()?.frame ?? cell.view.frame
                let viewport = BrowserTransitionSource.viewport(of: scroll, in: collection)
                XCTAssertTrue(viewport.insetBy(dx: -1, dy: -1).contains(shown))
                XCTAssertEqual(cell.representedURL, latest)
                XCTAssertLessThanOrEqual(cell.view.convert(cell.view.bounds, to: nil).maxY, window.contentLayoutRect.maxY + 1)
                RunLoop.main.run(until: Date().addingTimeInterval(0.018))
            }
            grid.setZoom(.nine)
            settle(grid)
        }
        _ = collection.onClick?(24, .shift)
        XCTAssertEqual(session.selection, IndexSet(integersIn: 21...24))
    }

    func testZoomKeepsFileOrderAndAnHonestPartialLastRow() throws {
        let (browser, _) = try makeWall()
        let grid = browser.gridController
        let urls = browser.session.items.map(\.url)
        for zoom in [GridZoom.nine, .seven, .five, .three, .seven, .nine] {
            grid.setZoom(zoom)
            let layout = try XCTUnwrap(grid.collection.collectionViewLayout)
            let frames = try (0..<photoCount).map {
                try XCTUnwrap(layout.layoutAttributesForItem(at: IndexPath(item: $0, section: 0))).frame
            }
            let lastY = try XCTUnwrap(frames.last).minY
            let expected = (photoCount - 1) % zoom.columns + 1
            XCTAssertEqual(frames.filter { abs($0.minY - lastY) < 0.5 }.count, expected)
            XCTAssertEqual(browser.session.items.map(\.url), urls)
            XCTAssertEqual(grid.collection.numberOfItems(inSection: 0), urls.count)
            XCTAssertNil(layout.layoutAttributesForItem(at: IndexPath(item: photoCount, section: 0)))
            for index in 1..<frames.count {
                XCTAssertTrue(frames[index].minY > frames[index - 1].minY ||
                              frames[index].minX > frames[index - 1].minX)
            }
        }
    }

    private func waitForScan(_ browser: BrowserController) {
        let deadline = Date().addingTimeInterval(20)
        while browser.scanning, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertFalse(browser.scanning)
    }

    private func settle(_ grid: MediaGridViewController) {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, grid.isTransitioning {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        // 动画的收尾在 completionHandler 里，再多跑一会儿让布局定下来。
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    }

    private func scroll(_ grid: MediaGridViewController, to y: CGFloat) {
        grid.scrollToOffsetForTesting(y)
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
    }

    /// 等一个条件成立，同时跑主 run loop（管线的结果都投递到这里）。
    @discardableResult
    private func wait(seconds: TimeInterval = 20, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        return condition()
    }

    /// 离开一个滚过的目录再回来：位置要记住，**而且那一屏的格子必须已经建出来**。
    ///
    /// 这条用例守的是契约（偏移记得住、视口里的格子覆盖完整）。它**守不住** 2026-09-15 用户报的
    /// 「个别目录点进去是空白，滑动一下才出来」那个时序 bug：那次失败依赖 AppKit 的显示周期，
    /// XCTest 里复现不出来——把修复换回旧实现，这条用例照样通过（实测 offset=700、可见 15…34、
    /// 格子 15…34）。那个 bug 的复现与回归靠 `Tests/Snapshot/LayoutProbe.swift` 的 `jump` 模式：
    /// 它开真实窗口走真实导航，旧实现渲染出来是一面空墙，修好后是有内容的一屏（图见 README
    /// 「构建与验证」）。
    func testReenteringAFolderRestoresThePositionAndBuildsItsCells() throws {
        let parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("GridReenter-\(UUID().uuidString)", isDirectory: true)
        let child = parent.appendingPathComponent("long", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: parent) }

        let context = try XCTUnwrap(CGContext(data: nil, width: 120, height: 120, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(NSColor.systemTeal.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 120, height: 120))
        let image = try XCTUnwrap(context.makeImage())
        for index in 0..<60 {
            let url = child.appendingPathComponent("p\(index).jpg")
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL,
                UTType.jpeg.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, image, nil)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
        }

        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        window.setFrame(NSRect(x: 0, y: 0, width: 1121, height: 570), display: false)
        window.makeKeyAndOrderFront(nil)
        addTeardownBlock { window.orderOut(nil) }
        browser.switchMode(.grid)
        browser.open(child)
        XCTAssertTrue(wait { !browser.session.isLoading && browser.session.items.count == 60 },
                      "先进入长目录（\(browser.session.items.count) 项）")
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        window.layoutIfNeeded()

        let grid = browser.gridController
        scroll(grid, to: 700)
        let visited = try anchor(grid)
        XCTAssertGreaterThan(visited.index, 0, "视口应当真的滚下去了")

        browser.open(parent)
        XCTAssertTrue(wait { !browser.session.isLoading && browser.session.directory == parent },
                      "离开长目录")
        browser.open(child)
        XCTAssertTrue(wait { !browser.session.isLoading && browser.session.items.count == 60 },
                      "再回到长目录")
        // 这里**故意不**调 `window.layoutIfNeeded()`：真实用户点进目录之后什么都不会做，等的是
        // AppKit 自己的显示周期。显式布局会把缺失的格子补上，等于把要抓的 bug 掩盖掉（实测如此）。
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))

        let clip = try XCTUnwrap(grid.collection.enclosingScrollView?.contentView)
        XCTAssertGreaterThan(clip.bounds.minY, 100, "回来应当回到上次那一行，而不是顶部")
        let visible = grid.visibleIndexesForTesting
        let cells = grid.cellIndicesForTesting
        XCTAssertFalse(visible.isEmpty)
        let middle = visible[visible.count / 2]
        let last = try XCTUnwrap(visible.last)
        XCTAssertTrue(cells.contains(middle),
                      "可见范围中间的格子没建出来：可见 \(visible.first ?? -1)...\(last)，实际格子 \(cells.first ?? -1)...\(cells.last ?? -1)")
        XCTAssertTrue(cells.contains(last),
                      "可见范围末尾的格子没建出来（曾经少一整行）：可见 \(visible.first ?? -1)...\(last)，实际格子 \(cells.first ?? -1)...\(cells.last ?? -1)")
    }

    /// 不只检查结束位置：点击之后的每一帧都应是新布局的正确位置。
    @MainActor
    func testSwitchingBrowsersIgnoresSelectionOutsideUsableViewport() throws {
        let (browser, window) = try makeWall()
        let grid = browser.gridController
        let list = browser.listController
        browser.session.select(index: 0)
        scroll(grid, to: 2200)
        let position = try XCTUnwrap(grid.browsingAnchor)
        XCTAssertGreaterThan(position, 0)
        browser.switchMode(.list)
        window.layoutIfNeeded()
        let viewport = BrowserTransitionSource.viewport(of: try XCTUnwrap(list.table.enclosingScrollView), in: list.table)
        XCTAssertTrue(list.table.rect(ofRow: position).intersects(viewport))
        XCTAssertEqual(browser.session.selection, [0])
        browser.session.clearSelection()
        list.scrollToOffsetForTesting(4800)
        let next = try XCTUnwrap(list.browsingAnchor)
        browser.switchMode(.grid)
        window.layoutIfNeeded()
        XCTAssertTrue(grid.visibleIndexes.contains(next))
        XCTAssertTrue(browser.session.selection.isEmpty)
    }

    func testScrollHistoryKeepsRecentlyUpdatedDirectories() {
        var history = ScrollHistory()
        for i in 0..<64 { history[String(i)] = CGFloat(i) }
        history["0"] = 128
        history["new"] = 900
        XCTAssertNil(history["1"])
        XCTAssertEqual(history["0"], 128)
        history["0"] = nil
        XCTAssertNil(history["0"])
    }

    func testStyleRadiusFollowsTheDisplayedCropAndReversesInPlace() throws {
        let (browser, _) = try makeWall()
        let grid = browser.gridController, path = IndexPath(item: 0, section: 0)
        XCTAssertTrue(wait { grid.thumbnail(at: 0) != nil })
        let cell = try XCTUnwrap(grid.collection.item(at: path) as? MediaGridItem)
        let layout = try XCTUnwrap(grid.collection.collectionViewLayout as? GridLayout)
        let initial = cell.presentedRadiusForTesting
        let end = GridStyle.square.cornerRadius(for: grid.zoom, photoArea: layout.photoArea)
        grid.setStyle(.square)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, abs(end - initial) > 0.1 {
            XCTAssertTrue(wait(seconds: 1) {
                let radius = cell.presentedRadiusForTesting
                return radius > min(initial, end) + 0.02 && radius < max(initial, end) - 0.02
            })
        }
        grid.setStyle(.fit)
        XCTAssertTrue(wait { !cell.isCroppingForTesting && abs(cell.presentedRadiusForTesting - initial) < 0.1 })
    }

    func testReenteringRowAlignedUnderToolbarDoesNotLoseARow() throws {
        let (browser, window) = try makeWall()
        let grid = browser.gridController
        let folder = try XCTUnwrap(browser.session.directory)
        let sibling = folder.appendingPathComponent("Other", isDirectory: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        browser.reloadFolder()
        waitForScan(browser)
        let clip = try XCTUnwrap(grid.collection.enclosingScrollView?.contentView)
        let layout = try XCTUnwrap(grid.collection.collectionViewLayout as? GridLayout)
        let path = IndexPath(item: 60, section: 0)
        let top = try XCTUnwrap(layout.layoutAttributesForItem(at: path)).frame.minY
        XCTAssertGreaterThan(clip.contentInsets.top, 0)
        scroll(grid, to: top - clip.contentInsets.top)
        let original = try XCTUnwrap(grid.browsingAnchor)
        XCTAssertEqual(original, path.item)
        for _ in 0..<2 {
            browser.open(sibling)
            waitForScan(browser)
            browser.open(folder)
            waitForScan(browser)
            window.layoutIfNeeded()
            XCTAssertEqual(grid.browsingAnchor, original)
            XCTAssertNotNil(grid.collection.item(at: path))
        }
    }

    func testStyleAndZoomDoNotAnimateTheScrollPosition() throws {
        let (browser, _) = try makeWall()
        let grid = browser.gridController
        grid.setZoom(.seven)
        settle(grid)
        scroll(grid, to: 1500)
        let start = try anchor(grid)
        let clip = try XCTUnwrap(grid.collection.enclosingScrollView?.contentView)

        for change in [{ grid.setStyle(.square) }, { grid.setZoom(.five) }] {
            _ = change()
            for _ in 0..<18 {
                let frame = try XCTUnwrap(grid.collection.collectionViewLayout?
                    .layoutAttributesForItem(at: IndexPath(item: start.index, section: 0))).frame
                XCTAssertEqual(frame.minY - clip.bounds.minY, start.top, accuracy: 1,
                               "重排不能先跳到别处、再用滚动动画滑回锚点")
                let cell = try XCTUnwrap(grid.collection.item(at: IndexPath(item: start.index, section: 0)))
                XCTAssertEqual(cell.view.frame.minY, frame.minY, accuracy: 1)
                let presented = cell.view.layer?.presentation()?.frame ?? cell.view.frame
                XCTAssertEqual(presented.minY, frame.minY, accuracy: 1,
                               "实际显示的格子也必须到位，不能只有布局数据正确")
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }
    }

    func testStyleKeepsEveryVisibleCellAndTheScrollOffsetFixedThroughout() throws {
        let (browser, _) = try makeWall()
        let grid = browser.gridController
        scroll(grid, to: 1600)
        let clip = try XCTUnwrap(grid.collection.enclosingScrollView?.contentView)
        let offset = clip.bounds.origin
        let contentSize = grid.collection.frame.size
        let visible = grid.visibleIndexes
        let frames = try visible.map { index in
            try XCTUnwrap(grid.collection.item(at: IndexPath(item: index, section: 0))).view.frame
        }
        // 包括动画中途反向，禁止“滚过去又回来”。
        for style in [GridStyle.square, .fit, .square, .fit] {
            grid.setStyle(style)
            for _ in 0..<6 {
                XCTAssertEqual(clip.bounds.origin, offset)
                XCTAssertEqual(grid.collection.frame.size, contentSize)
                XCTAssertEqual(grid.visibleIndexes, visible)
                for (index, frame) in zip(visible, frames) {
                    let cell = try XCTUnwrap(grid.collection.item(at: IndexPath(item: index, section: 0)) as? MediaGridItem)
                    XCTAssertEqual(cell.view.frame, frame)
                    XCTAssertEqual(cell.thumbFrameForTesting.size.width, frame.width, accuracy: 0.5)
                    XCTAssertEqual(cell.thumbFrameForTesting.size.height, frame.width, accuracy: 0.5)
                    let presented = cell.view.layer?.presentation()?.frame ?? cell.view.frame
                    XCTAssertEqual(presented.minY, frame.minY, accuracy: 1)
                }
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }
        settle(grid)
        XCTAssertEqual(clip.bounds.origin, offset)
    }

    func testZoomDoesNotLeaveOldCellsOverTheNewGrid() throws {
        let (browser, _) = try makeWall(width: 1740, height: 920)
        let grid = browser.gridController
        scroll(grid, to: 1700)
        var observed = grid.collection.visibleItems().compactMap { $0 as? MediaGridItem }
        for zoom in [GridZoom.seven, .nine, .three, .five] {
            grid.setZoom(zoom)
            for _ in 0..<15 {
                observed += grid.collection.visibleItems().compactMap { $0 as? MediaGridItem }
                var seen = Set<ObjectIdentifier>()
                for cell in observed where seen.insert(ObjectIdentifier(cell)).inserted {
                    guard cell.view.isDescendant(of: grid.collection),
                          !cell.view.isHiddenOrHasHiddenAncestor,
                          let url = cell.representedURL,
                          let index = browser.session.items.firstIndex(where: { $0.url == url }) else { continue }
                    let actual = cell.view.convert(cell.view.bounds, to: grid.collection)
                    guard actual.intersects(grid.collection.visibleRect) else { continue }
                    let expected = try XCTUnwrap(grid.collection.collectionViewLayout?
                        .layoutAttributesForItem(at: IndexPath(item: index, section: 0))).frame
                    XCTAssertEqual(actual.minY, expected.minY, accuracy: 1, "旧格子不能留在新网格上方")
                    XCTAssertEqual(actual.width, expected.width, accuracy: 1, "不能残留旧尺寸的格子")
                }
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }
    }

    func testRapidRoundTripsKeepTheOriginalPhotoAndOffset() throws {
        let (browser, _) = try makeWall()
        let grid = browser.gridController
        grid.setZoom(.nine)
        settle(grid)
        scroll(grid, to: 1200)
        let start = try anchor(grid)
        let clip = try XCTUnwrap(grid.collection.enclosingScrollView?.contentView)
        let offset = clip.bounds.minY
        for _ in 0..<3 {
            for zoom in [GridZoom.seven, .five, .three, .five, .seven, .nine] {
                grid.setZoom(zoom)
                RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            }
            grid.setStyle(.square)
            grid.setStyle(.fit)
        }
        settle(grid)
        XCTAssertEqual(try anchor(grid).index, start.index)
        XCTAssertEqual(clip.bounds.minY, offset, accuracy: 1,
                       "连续往返不得因为每次改用新行的第一张照片而累积漂移")
    }

    func testUserScrollAfterChangingLayoutReplacesTheAnchor() throws {
        let (browser, _) = try makeWall()
        let grid = browser.gridController
        scroll(grid, to: 1800)
        grid.setStyle(.square)
        scroll(grid, to: 2700)
        let userPosition = try anchor(grid)
        grid.setStyle(.fit)
        settle(grid)
        XCTAssertEqual(try anchor(grid).index, userPosition.index)
        XCTAssertEqual(try anchor(grid).top, userPosition.top, accuracy: 1)
    }

    func testShrinkingAPartiallyClippedLargeTileKeepsItVisible() throws {
        let (browser, _) = try makeWall()
        let grid = browser.gridController
        grid.setZoom(.three)
        settle(grid)
        let layout = try XCTUnwrap(grid.collection.collectionViewLayout as? GridLayout)
        let frame = try XCTUnwrap(layout.layoutAttributesForItem(at: IndexPath(item: 60, section: 0))).frame
        scroll(grid, to: frame.maxY - 8)
        let before = try anchor(grid)
        let clip = try XCTUnwrap(grid.collection.enclosingScrollView?.contentView)
        let offset = clip.bounds.minY
        grid.setZoom(.nine)
        settle(grid)
        XCTAssertTrue(grid.visibleIndexes.contains(before.index), "缩小不能把原来只露出底边的照片完全甩出视口")
        grid.setZoom(.three)
        settle(grid)
        XCTAssertEqual(clip.bounds.minY, offset, accuracy: 1)
    }

    func testOrdinaryReloadDoesNotRestoreAnOldDirectoryOffset() throws {
        let (browser, _) = try makeWall()
        let grid = browser.gridController
        let root = try XCTUnwrap(browser.session.directory)
        let other = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: other) }
        scroll(grid, to: 1200)
        browser.open(other)
        waitForScan(browser)
        browser.open(root)
        waitForScan(browser)
        settle(grid)
        scroll(grid, to: 2100)
        let clip = try XCTUnwrap(grid.collection.enclosingScrollView?.contentView)
        let offset = clip.bounds.minY
        grid.reload()
        settle(grid)
        XCTAssertEqual(clip.bounds.minY, offset, accuracy: 1, "普通 UI 更新不能重新套用上次进入目录的位置")
    }

    /// 图一 → 图二：在中间点"放大"，原来那张照片必须还在原地。
    func testZoomInAnchorsTheTopPhoto() throws {
        let (browser, window) = try makeWall()
        let grid = browser.gridController
        window.layoutIfNeeded()

        grid.setZoom(.nine)
        settle(grid)
        scroll(grid, to: 2000)
        let before = try anchor(grid)

        grid.setZoom(.seven)
        settle(grid)
        let after = try anchor(grid)

        XCTAssertEqual(after.index, before.index, accuracy: 9, "放大之后视口顶部应该还是同一张照片附近")
        XCTAssertEqual(after.top, before.top, accuracy: 1,
                       "放大之后这张照片必须还在同一个像素位置（原来 \(before.top)，现在 \(after.top)）")
    }

    /// 反方向：点"缩小"同样不能动。
    func testZoomOutAnchorsTheTopPhoto() throws {
        let (browser, window) = try makeWall()
        let grid = browser.gridController
        window.layoutIfNeeded()

        grid.setZoom(.seven)
        settle(grid)
        scroll(grid, to: 2000)
        let before = try anchor(grid)

        grid.setZoom(.nine)
        settle(grid)
        let after = try anchor(grid)

        XCTAssertEqual(after.index, before.index, accuracy: 9, "缩小之后视口顶部应该还是同一张照片附近")
        XCTAssertEqual(after.top, before.top, accuracy: 1,
                       "缩小之后这张照片必须还在同一个像素位置（原来 \(before.top)，现在 \(after.top)）")
    }

    /// 四档一路走下来，每一档都钉住；再一路走回去，位置也不能累积漂移。
    func testSteppingThroughEveryTierNeverMovesTheAnchor() throws {
        let (browser, window) = try makeWall()
        let grid = browser.gridController
        window.layoutIfNeeded()

        grid.setZoom(.nine)
        settle(grid)
        scroll(grid, to: 1200)
        let start = try anchor(grid)

        for zoom in [GridZoom.five, .three] {
            grid.setZoom(zoom)
            settle(grid)
            let now = try anchor(grid)
            XCTAssertEqual(now.index, start.index, accuracy: 9, "\(zoom.title)：换档后顶部照片变了")
            XCTAssertEqual(now.top, start.top, accuracy: 1,
                           "\(zoom.title)：照片挪了位置（原来 \(start.top)，现在 \(now.top)）")
        }
        for zoom in [GridZoom.five, .nine] {
            grid.setZoom(zoom)
            settle(grid)
            let now = try anchor(grid)
            XCTAssertEqual(now.index, start.index, accuracy: 9, "\(zoom.title)：走回来之后顶部照片变了")
            XCTAssertEqual(now.top, start.top, accuracy: 1,
                           "\(zoom.title)：一来一回必须回到原位（原来 \(start.top)，现在 \(now.top)）")
        }
    }

    /// 图四 → 图五：换成正方形，画面不能往上飞。
    func testSquareStyleAnchorsTheTopPhoto() throws {
        let (browser, window) = try makeWall()
        let grid = browser.gridController
        window.layoutIfNeeded()

        grid.setZoom(.seven)
        settle(grid)
        scroll(grid, to: 2000)
        let before = try anchor(grid)

        grid.setStyle(.square)
        settle(grid)
        let after = try anchor(grid)

        XCTAssertEqual(after.index, before.index, accuracy: 1, "换正方形之后视口顶部应该还是同一张照片")
        XCTAssertEqual(after.top, before.top, accuracy: 1,
                       "换正方形之后这张照片必须还在同一个像素位置（原来 \(before.top)，现在 \(after.top)）")
    }

    /// 图六 → 图九：正方形换回适应，一来一回同样不能漂。
    func testSwitchingBackToFitReturnsToTheSamePlace() throws {
        let (browser, window) = try makeWall()
        let grid = browser.gridController
        window.layoutIfNeeded()

        grid.setZoom(.seven)
        settle(grid)
        scroll(grid, to: 1500)
        let start = try anchor(grid)

        for style in [GridStyle.square, .fit, .square, .fit] {
            grid.setStyle(style)
            settle(grid)
            let now = try anchor(grid)
            XCTAssertEqual(now.index, start.index, accuracy: 1, "\(style.title)：顶部照片变了")
            XCTAssertEqual(now.top, start.top, accuracy: 1,
                           "\(style.title)：一来一回往上挪了（原来 \(start.top)，现在 \(now.top)）")
        }
    }

    /// 图七 → 图九：已经在顶部时切排列，位置也一点都不该动。
    ///
    /// 不只是第一排上沿，格子高度也应完全不变；标题不参与行高变化。
    func testSwitchingStyleAtTheVeryTopStaysAtTheVeryTop() throws {
        let (browser, window) = try makeWall()
        let grid = browser.gridController
        window.layoutIfNeeded()

        grid.setZoom(.seven)
        settle(grid)
        let clip = try XCTUnwrap(grid.collection.enclosingScrollView?.contentView)
        XCTAssertEqual(clip.bounds.minY, -clip.contentInsets.top, accuracy: 0.001, "起步就该在顶部")

        /// 第一格在滚动视图坐标里占的那块：上沿就是它在屏幕上离视口顶边多远。
        func firstCell() throws -> (top: CGFloat, height: CGFloat) {
            let path = IndexPath(item: 0, section: 0)
            let cell = try XCTUnwrap(grid.collection.item(at: path), "第一格必须在屏上")
            let frame = cell.view.convert(cell.view.bounds, to: clip)
            return (frame.minY, frame.height)
        }
        let fit = try firstCell()

        for style in [GridStyle.square, .fit, .square, .fit] {
            grid.setStyle(style)
            settle(grid)
            XCTAssertEqual(clip.bounds.minY, -clip.contentInsets.top, accuracy: 0.001,
                           "\(style.title)：在顶部切排列不能往上跑")
            let now = try firstCell()
            XCTAssertEqual(now.top, fit.top, accuracy: 0.5,
                           "\(style.title)：第一排照片的上沿不能动（原来 \(fit.top)，现在 \(now.top)）")
            XCTAssertEqual(now.height, fit.height, accuracy: 0.5,
                           "切换裁切不改变任何格子的高度")
        }
    }

    /// 滚到底部时换档：锚点会被"内容不够长"顶住，这时只许夹取，不许翻到别处。
    func testZoomAtTheBottomClampsInsteadOfJumping() throws {
        let (browser, window) = try makeWall()
        let grid = browser.gridController
        window.layoutIfNeeded()

        grid.setZoom(.nine)
        settle(grid)
        let clip = try XCTUnwrap(grid.collection.enclosingScrollView?.contentView)
        let bottom = max(0, grid.collection.frame.height - clip.bounds.height)
        scroll(grid, to: bottom)
        let before = try anchor(grid)

        grid.setZoom(.five)
        settle(grid)

        let layout = try XCTUnwrap(grid.collection.collectionViewLayout as? GridLayout)
        let now = try anchor(grid)
        XCTAssertEqual(now.index, before.index, accuracy: layout.columns,
                       "期望仍看到换档前的照片，不能用旧偏移套新布局算期望值")
        let frame = try XCTUnwrap(layout.layoutAttributesForItem(at: IndexPath(item: before.index, section: 0))).frame
        XCTAssertEqual(frame.minY - clip.bounds.minY, before.top, accuracy: 1)
        XCTAssertLessThanOrEqual(clip.bounds.minY, max(0, grid.collection.frame.height - clip.bounds.height) + 0.5)
    }

    /// 闪一下的根源是"换完之后视口里出现了空白的格子"。
    ///
    /// 直接检查换档返回当帧已缓存的图是否绑定到新格子，随后再核对落定位置。
    func testZoomNeverLeavesBlankCellsInTheViewport() throws {
        let (browser, window) = try makeWall()
        let grid = browser.gridController
        window.layoutIfNeeded()

        grid.setZoom(.nine)
        settle(grid)
        scroll(grid, to: 800)
        let before = try anchor(grid)
        let original = Set(grid.visibleIndexesForTesting)
        XCTAssertTrue(wait { original.allSatisfy { grid.thumbnail(at: $0) != nil } })

        grid.setZoom(.five)
        // Do not run the event loop or trigger another layout before this check.
        let common = original.intersection(grid.visibleIndexesForTesting)
        XCTAssertTrue(common.contains(before.index))
        for index in common {
            let path = IndexPath(item: index, section: 0)
            let item = try XCTUnwrap(browser.session.item(at: index))
            let cell = try XCTUnwrap(grid.collection.item(at: path) as? MediaGridItem)
            XCTAssertFalse(cell.view.isHiddenOrHasHiddenAncestor)
            XCTAssertNotNil(cell.displayedContent(for: item)?.image, "换档首帧缺图或文件身份不符 \(index)")
        }
        settle(grid)

        let clip = try XCTUnwrap(grid.collection.enclosingScrollView?.contentView)
        let layout = try XCTUnwrap(grid.collection.collectionViewLayout as? GridLayout)
        let firstRow = max(0, Int((clip.bounds.minY - layout.sectionInset.top) / layout.pitchY))
        let expected = firstRow * layout.columns
        let now = try anchor(grid)
        XCTAssertEqual(now.index, expected, accuracy: layout.columns,
                       "换完档之后视口顶部应当还在同一行附近")
        XCTAssertGreaterThanOrEqual(before.index, expected - layout.columns,
                                    "换档之后顶部那张照片被甩出了视口")

        var blank: [Int] = []
        for index in expected..<min(photoCount, expected + layout.columns * 3) {
            let path = IndexPath(item: index, section: 0)
            guard let cell = grid.collection.item(at: path) as? MediaGridItem else { continue }
            if grid.thumbnail(at: index) != nil, cell.thumbFrameForTesting.width <= 0 { blank.append(index) }
        }
        print("ANCHOR viewportFirstRow=\(firstRow) blank=\(blank.count)")
        XCTAssertTrue(blank.isEmpty, "换完之后视口里有没画上照片的格子：\(blank)")
    }
}
