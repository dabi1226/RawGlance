import XCTest
import AppKit
@testable import PhotoBrowser

/// The toolbar's view switcher must always show the mode that is actually installed.
///
/// The Liquid Glass group hosts AppKit's segmented control and its selected state.
final class ViewSwitcherTests: XCTestCase {

    func testToolbarControlsStayAtFixedPixelPositionsAndDisableCleanlyAcrossModesAndFilters() throws {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        browser.showWindow(nil)
        window.setFrame(NSRect(x: 0, y: 0, width: 1320, height: 860), display: false)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        window.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        window.layoutIfNeeded()

        let toolbar = try XCTUnwrap(browser.toolbarForTesting)
        XCTAssertFalse(toolbar.items.contains { $0.itemIdentifier == .zoomLabel })
        XCTAssertFalse(toolbar.items.contains { $0.itemIdentifier == .folderPath })
        XCTAssertFalse(toolbar.items.contains { $0.itemIdentifier == .navigationUp })

        let tracked: [NSToolbarItem.Identifier] = [
            .viewMode, .zoomLevel, .gridStyle, .sortOrder, .contentFilter, .photoSearch, .photoInfo
        ]
        func snapshotFrames() throws -> [NSToolbarItem.Identifier: NSRect] {
            window.layoutIfNeeded()
            var out: [NSToolbarItem.Identifier: NSRect] = [:]
            for id in tracked {
                let item = try XCTUnwrap(toolbar.items.first { $0.itemIdentifier == id }, "缺少工具栏项 \(id.rawValue)")
                XCTAssertFalse(item.isHidden, "\(id.rawValue) 不得被隐藏抽走，否则相邻按钮会跳动")
                if let view = item.view, view.superview != nil {
                    out[id] = view.convert(view.bounds, to: nil)
                }
            }
            return out
        }

        browser.switchMode(.grid)
        let baseline = try snapshotFrames()
        XCTAssertGreaterThanOrEqual(baseline.count, 5)

        for mode: ViewMode in [.list, .single, .grid, .list, .grid] {
            browser.switchMode(mode)
            let now = try snapshotFrames()
            for (id, baseRect) in baseline {
                let rect = try XCTUnwrap(now[id])
                XCTAssertEqual(rect.minX, baseRect.minX, accuracy: 0.5,
                               "切到 \(mode.title) 时 \(id.rawValue) 水平位置跳动了（\(baseRect.minX) -> \(rect.minX)）")
                XCTAssertEqual(rect.width, baseRect.width, accuracy: 0.5,
                               "切到 \(mode.title) 时 \(id.rawValue) 宽度变化了（\(baseRect.width) -> \(rect.width)）")
            }
            let zoomControl = try XCTUnwrap((toolbar.items.first { $0.itemIdentifier == .zoomLevel } as? GlassToolbarItem)?.control)
            let styleControl = try XCTUnwrap((toolbar.items.first { $0.itemIdentifier == .gridStyle } as? GlassToolbarItem)?.control)
            XCTAssertEqual(zoomControl.isEnabled, mode != .list, "列表下缩放按钮置灰保留原位，网格与大图下启用")
            XCTAssertEqual(styleControl.isEnabled, mode == .grid, "非网格模式下排列按钮置灰保留原位")
        }

        for filter in [ContentFilter.raw, .images, .videos, .all] {
            browser.session.filter = filter
            browser.refreshUI()
            let now = try snapshotFrames()
            for (id, baseRect) in baseline {
                let rect = try XCTUnwrap(now[id])
                XCTAssertEqual(rect.minX, baseRect.minX, accuracy: 0.5,
                               "切换筛选 \(filter.title) 时 \(id.rawValue) 水平位置跳动了")
                XCTAssertEqual(rect.width, baseRect.width, accuracy: 0.5,
                               "切换筛选 \(filter.title) 时 \(id.rawValue) 宽度变化了")
            }
        }

        for key in [SortKey.size, .dateModified, .dateCreated, .kind, .name] {
            browser.session.toggleSort(key)
            let now = try snapshotFrames()
            for (id, baseRect) in baseline {
                let rect = try XCTUnwrap(now[id])
                XCTAssertEqual(rect.minX, baseRect.minX, accuracy: 0.5,
                               "切换排序 \(key.title) 时 \(id.rawValue) 水平位置跳动了")
                XCTAssertEqual(rect.width, baseRect.width, accuracy: 0.5,
                               "切换排序 \(key.title) 时 \(id.rawValue) 宽度变化了")
            }
        }
    }

    /// 视图切换是一个承载系统分段控件的工具栏项。
    private func modeControl(_ browser: BrowserController) throws -> NSSegmentedControl {
        let toolbar = try XCTUnwrap(browser.toolbarForTesting, "窗口必须有工具栏")
        let item = try XCTUnwrap(toolbar.items.first { $0.itemIdentifier == .viewMode },
                                 "工具栏里必须有视图切换项")
        let glassItem = try XCTUnwrap(item as? GlassToolbarItem, "工具栏采用 AppKit 的液态玻璃")
        XCTAssertTrue(glassItem.glass.effectIsInteractive)
        XCTAssertEqual(item.menuFormRepresentation?.submenu?.items.map(\.title), ViewMode.allCases.map(\.title))
        let control = glassItem.control
        XCTAssertEqual(control.segmentCount, ViewMode.allCases.count, "三个视图都要有分段")
        return control
    }

    func testSwitcherShowsTheModeThatIsInstalled() throws {
        let browser = BrowserController()
        browser.showWindow(nil)
        browser.window?.contentView?.layoutSubtreeIfNeeded()

        for mode in ViewMode.allCases {
            browser.switchMode(mode)
            browser.window?.contentView?.layoutSubtreeIfNeeded()
            let control = try modeControl(browser)
            XCTAssertEqual(control.selectedSegment, mode.rawValue,
                           "切到「\(mode.title)」后，切换器高亮的应当是第 \(mode.rawValue + 1) 段，"
                           + "实际是 \(control.selectedSegment + 1)")
        }
        browser.window?.orderOut(nil)
    }

    /// The switcher is also the input path: choosing a segment must install that mode, not just
    /// highlight it.
    func testChoosingASegmentInstallsThatMode() throws {
        let browser = BrowserController()
        browser.showWindow(nil)
        browser.window?.contentView?.layoutSubtreeIfNeeded()

        for mode in ViewMode.allCases {
            let control = try modeControl(browser)
            control.selectedSegment = mode.rawValue
            browser.setViewMode(control)
            browser.window?.contentView?.layoutSubtreeIfNeeded()
            XCTAssertEqual(browser.viewModeForTesting, "\(mode)",
                           "选中「\(mode.title)」这一段之后，实际模式应当是 \(mode)")
        }
        browser.window?.orderOut(nil)
    }
}
