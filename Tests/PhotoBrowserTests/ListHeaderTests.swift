import XCTest
import AppKit
@testable import PhotoBrowser
@testable import PhotoBrowserCore

/// The list view is a real `NSTableView`, and a table with sortable columns has to show its
/// header, follow Finder's zero-teleport sorting & drag-sweep selection rules, and update the
/// right EXIF inspector's top preview image.
final class ListHeaderTests: WallTestCase {

    private func table(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        for sub in view.subviews {
            if let found = table(in: sub) { return found }
        }
        return nil
    }

    func testListShowsItsColumnHeaderInsideTheContentArea() throws {
        let browser = BrowserController()
        browser.showWindow(nil)
        browser.switchMode(.list)
        browser.window?.contentView?.layoutSubtreeIfNeeded()

        let window = try XCTUnwrap(browser.window)
        defer { window.orderOut(nil) }
        let listView = browser.listController.view
        let found = try XCTUnwrap(table(in: listView), "列表模式里必须有一个 NSTableView")

        let header = try XCTUnwrap(found.headerView, "表格必须设置表头视图，否则列名和排序入口都没有")
        XCTAssertFalse(header.isHidden, "表头不得被隐藏")
        XCTAssertFalse(found.verticalMotionCanBeginDrag, "列表必须关闭垂直拖拽单文件，让鼠标上下拖动做访达式连续滑选多选")

        let headerInWindow = header.convert(header.bounds, to: nil)
        let contentInWindow = try XCTUnwrap(window.contentView).convert(
            try XCTUnwrap(window.contentView).bounds, to: nil)
        XCTAssertGreaterThan(headerInWindow.height, 1, "表头高度为 0")
        XCTAssertTrue(contentInWindow.intersects(headerInWindow),
                      "表头必须落在可视内容区内，实际 \(NSStringFromRect(headerInWindow))")
    }

    /// 用户现场复现：
    /// 1. 往下滑过之后再拉回顶部，点击按「大小」排序，绝不能被旧的目录偏移拽回下面去；
    /// 2. 排好序后点顶部的第一张（最大项），再点一次「大小」反向排序，视口必须照访达规矩稳在顶部，不能乱飞；
    /// 3. 排序指示器与顶栏/菜单全局排序双向同步，展开右侧信息面板时顶部带预览缩略图。
    func testListSortingNeverTeleportsViewportSyncsHeadersAndShowsInspectorPreview() throws {
        let longFolder = root.appendingPathComponent("LongList", isDirectory: true)
        try fm.createDirectory(at: longFolder, withIntermediateDirectories: true)
        for index in 0..<80 {
            let url = longFolder.appendingPathComponent(String(format: "img_%03d.jpg", index))
            try writeJPEG(url, width: 160 + (index % 5) * 40, height: 120 + (index % 3) * 40, number: index + 1)
        }

        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        browser.showWindow(nil)
        window.setFrame(NSRect(x: 0, y: 0, width: 1360, height: 680), display: false)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }

        if browser.inspectorCollapsed { browser.toggleInspector() }
        browser.switchMode(.list)
        browser.open(longFolder)
        XCTAssertTrue(spin(seconds: 20) { !browser.scanning && browser.session.items.count == 80 })
        window.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        window.layoutIfNeeded()

        let list = browser.listController
        let topY = list.topScrollOffsetForTesting

        // 先往下滚到深处，再模拟用户手动拉回最顶部。
        list.scrollToOffsetForTesting(900)
        XCTAssertGreaterThan(list.scrollOffsetForTesting, 400)
        list.scrollToTopForTesting()
        XCTAssertEqual(list.scrollOffsetForTesting, topY, accuracy: 1.0)

        // 点击按「大小」降序：视口必须稳稳停在顶部，不能跳回 900！
        browser.sortBySize()
        window.layoutIfNeeded()
        XCTAssertEqual(browser.session.sortKey, .size)
        XCTAssertFalse(browser.session.ascending)
        XCTAssertEqual(list.table.sortDescriptors.first?.key, "\(SortKey.size.rawValue)")
        XCTAssertEqual(list.table.sortDescriptors.first?.ascending, false)
        XCTAssertEqual(list.scrollOffsetForTesting, topY, accuracy: 1.0,
                       "拉回顶部后点大小排序，视口必须停在顶部，不能跳回之前的滚动偏移")

        // 点选顶部第一行（最大的那张），再点一次「大小」切换为升序（这张图跑到了第 79 行末尾）：
        // 按访达逻辑，视口仍然保持在顶部看新的榜首，选中状态跟着那张图保留在第 79 行，绝不乱飞！
        let largestURL = try XCTUnwrap(browser.session.item(at: 0)?.url)
        browser.session.select(index: 0)
        XCTAssertTrue(spin(seconds: 5) { browser.inspector.hasPreviewImageForTesting },
                      "右侧 EXIF 面板顶部应像访达预览栏一样展示当前选中照片的缩略图")

        browser.sortBySize()
        window.layoutIfNeeded()
        XCTAssertTrue(browser.session.ascending)
        XCTAssertEqual(list.table.sortDescriptors.first?.ascending, true)
        XCTAssertEqual(list.scrollOffsetForTesting, topY, accuracy: 1.0,
                       "选中第一行再反向排序时，视口必须稳在顶部看新榜首，不能飞到别处")
        XCTAssertEqual(browser.session.currentURL, largestURL, "原先选中的文件在模型里仍保持选中")
    }
}
