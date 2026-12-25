import XCTest
import AppKit
@testable import PhotoBrowser

/// 边栏的外观契约。
///
/// 用户 2026-09-15 报告：选中行的高亮"左边是圆角，右边是直角，拖一下边栏宽度就正常了"。
/// 原因是表格宽度停在创建时那一次（实测 200 点），可视区只有 180 点，整行（连同 AppKit 画的
/// 高亮胶囊）右端伸到了裁剪区外面。同时要求配色别全刷成灰：位置与文件夹用强调色、磁盘保持中性灰。
final class SidebarAppearanceTests: WallTestCase {

    private func makeBrowser() throws -> (BrowserController, NSWindow) {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        window.setFrame(NSRect(x: 0, y: 0, width: 1280, height: 800), display: false)
        window.makeKeyAndOrderFront(nil)
        browser.open(library)
        XCTAssertTrue(spin(seconds: 20) { !browser.scanning })
        let sections = browser.sidebarRowSummariesForTesting.filter(\.isSection).map(\.title)
        XCTAssertEqual(sections, ["个人收藏", "位置"], "浏览目录后侧栏只展示书签与挂载卷")
        XCTAssertEqual(browser.sidebarSelectedRowForTesting, -1, "普通目录不应该添加一个新的侧栏入口")
        browser.sidebar.selectDirectory(fm.homeDirectoryForCurrentUser)
        window.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        window.layoutIfNeeded()
        return (browser, window)
    }

    func testSelectionCapsuleStaysInsideTheVisibleWidth() throws {
        let (browser, window) = try makeBrowser()
        defer { window.orderOut(nil) }

        let widths = browser.sidebarWidthsForTesting
        XCTAssertEqual(widths.table, widths.visible, accuracy: 0.5,
                       "表格宽度要跟上可视宽度（表格 \(widths.table) / 可视 \(widths.visible)）")

        // 源列表的高亮胶囊是 AppKit 画的（实测它不调用行视图的 `drawSelection`），所以这里钉的是
        // 决定它形状的那件事：整行必须落在可视宽度里，否则右端的圆角会被裁成直角。
        let row = try XCTUnwrap(browser.sidebarSelectedRowFrameForTesting, "边栏应有一行处于选中状态")
        XCTAssertGreaterThanOrEqual(row.minX, -0.5, "行左端不该跑到可视区外面：\(row)")
        XCTAssertLessThanOrEqual(row.maxX, widths.visible + 0.5,
                                 "整行必须落在可视宽度里，否则高亮右端会被裁成直角：\(row) 可视 \(widths.visible)")
        XCTAssertGreaterThan(row.width, 40, "行要横跨整栏：\(row)")
    }

    func testPlacesUseAccentWhileVolumesStayNeutral() throws {
        let (browser, window) = try makeBrowser()
        defer { window.orderOut(nil) }
        let accent = try XCTUnwrap(NSColor.controlAccentColor.usingColorSpace(.sRGB))
        // 用户选"石墨"这类中性强调色时，强调色和中性灰本来就分不出来，"磁盘不能是强调色"那条
        // 就没有意义了——但"位置用强调色"仍然成立，照常检查。
        let chromatic = max(accent.redComponent, accent.greenComponent, accent.blueComponent)
            - min(accent.redComponent, accent.greenComponent, accent.blueComponent) > 0.05

        // 选中外观不跟随窗口焦点（`StableViewRowView.isEmphasized` 恒为 false）：胶囊固定是柔和的
        // 中性底，激活窗口那一刻不会换色，也就没有"闪一下"。图标因此保持各自的配色，不翻白。
        let selected = browser.sidebarSelectedRowForTesting
        XCTAssertGreaterThanOrEqual(selected, 0, "边栏应有一行被选中")
        XCTAssertEqual(browser.sidebarRowEmphasisForTesting(row: selected), false,
                       "选中外观必须与窗口焦点无关，否则激活时会换色闪一下")

        var checked = 0
        for (row, entry) in browser.sidebarRowSummariesForTesting.enumerated() where !entry.isSection {
            guard let tint = browser.sidebarIconTintForTesting(row: row)?.usingColorSpace(.sRGB) else { continue }
            let matchesAccent = abs(tint.redComponent - accent.redComponent) < 0.02
                && abs(tint.greenComponent - accent.greenComponent) < 0.02
                && abs(tint.blueComponent - accent.blueComponent) < 0.02
            if entry.isVolume {
                if chromatic { XCTAssertFalse(matchesAccent, "挂载的磁盘保持中性灰：\(entry.title)") }
            } else {
                XCTAssertTrue(matchesAccent, "位置与文件夹用强调色：\(entry.title)")
            }
            checked += 1
        }
        XCTAssertGreaterThan(checked, 3, "边栏应当有若干可检查的行")
    }
}
