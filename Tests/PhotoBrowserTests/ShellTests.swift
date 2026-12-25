import XCTest
import AppKit
import ImageIO
import UniformTypeIdentifiers
@testable import PhotoBrowser
@testable import PhotoBrowserCore

/// Phase A contract for the window shell.
///
/// These assertions encode the user's hard requirements, so they cannot be silently undone:
/// the app must follow the system appearance instead of forcing one, and the chrome must be
/// real AppKit chrome (`NSToolbar` + `NSSplitViewController`) rather than hand-built views.
final class ShellTests: XCTestCase {

    func testInspectorOpensAtReadableWidthWithoutLateCorrection() throws {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        let shell = try XCTUnwrap(window.contentViewController as? BrowserSplitViewController)
        window.setFrame(NSRect(x: 0, y: 0, width: 1200, height: 800), display: false)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        shell.inspectorItem.isCollapsed = true
        window.layoutIfNeeded()
        shell.isInspectorCollapsed = false
        // 检查动画期间的实际视图宽度，不能先用窄文字列展开，结束再突然撑宽。
        let deadline = Date().addingTimeInterval(0.5)
        var widths: [CGFloat] = []
        while Date() < deadline {
            window.layoutIfNeeded()
            let width = browser.inspector.frame.width
            if width > 1 { widths.append(width) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.015))
        }
        XCTAssertFalse(widths.isEmpty)
        XCTAssertTrue(widths.allSatisfy { $0 >= InspectorView.preferredWidth - 1 },
                      "面板的文字布局从展开开始就应有足够宽度：\(widths)")

        shell.isInspectorCollapsed = true
        RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        shell.isInspectorCollapsed = false
        RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        shell.isInspectorCollapsed = true
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        window.layoutIfNeeded()
        XCTAssertTrue(shell.inspectorItem.isCollapsed)
        let content = shell.contentItem.viewController.view
        XCTAssertEqual(content.convert(content.bounds, to: shell.splitView).maxX,
                       shell.splitView.bounds.maxX, accuracy: 1,
                       "快速关闭后不能被旧展开回调重新挤窄内容")
    }

    func testFilmstripResizeKeepsVisibleSelection() throws {
        let strip = FilmstripView(frame: NSRect(x: 0, y: 0, width: 620, height: FilmstripView.preferredHeight))
        strip.reset(files: (0..<20).map { URL(fileURLWithPath: "/tmp/strip-\($0).jpg") })
        strip.setSelection(4)
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        let selected = try XCTUnwrap(strip.selectedFrameForTesting)
        XCTAssertTrue(strip.contentView.bounds.contains(selected), "初始视口 \(strip.contentView.bounds)，选择 \(selected)")
        strip.setFrameSize(NSSize(width: 300, height: FilmstripView.preferredHeight))
        strip.layoutSubtreeIfNeeded()
        XCTAssertTrue(strip.contentView.bounds.contains(selected), "窗口缩窄后选择不能消失在右侧：\(strip.contentView.bounds)，选择 \(selected)")
    }

    func testFilmstripResizeDoesNotReturnToSelectionAfterManualScroll() throws {
        let strip = FilmstripView(frame: NSRect(x: 0, y: 0, width: 620, height: FilmstripView.preferredHeight))
        strip.reset(files: (0..<20).map { URL(fileURLWithPath: "/tmp/strip-\($0).jpg") })
        strip.setSelection(4)
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        strip.contentView.scroll(to: NSPoint(x: 1000, y: 0))
        strip.reflectScrolledClipView(strip.contentView)
        let offset = strip.contentView.bounds.minX
        strip.setFrameSize(NSSize(width: 300, height: FilmstripView.preferredHeight))
        strip.layoutSubtreeIfNeeded()
        XCTAssertEqual(strip.contentView.bounds.minX, offset, accuracy: 0.5,
                       "用户滚开的选择不应在缩窄时抢回视口")
    }

    func testWindowDoesNotForceAnAppearance() throws {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)

        XCTAssertNil(window.appearance,
                     "窗口不得强制指定外观：写死 appearance 会让浅色模式失效。交给系统跟随外观。")
    }

    func testWindowUsesRealSystemToolbar() throws {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)

        XCTAssertNotNil(window.toolbar, "顶部必须是真正的 NSToolbar，不是自绘的 NSView")
        XCTAssertTrue(window.toolbar is NSToolbar)
        XCTAssertFalse(window.toolbar?.items.isEmpty ?? true, "工具栏不能没有项目")
    }

    func testWindowUsesSystemTitlebar() throws {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)

        XCTAssertEqual(window.titleVisibility, .visible,
                       "使用系统标题栏时应显示标题；隐藏标题是为了配合自绘顶栏，原生方案不需要")
    }

    func testWindowContentIsSplitViewController() throws {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)

        XCTAssertTrue(window.contentViewController is NSSplitViewController,
                      "侧栏/内容/信息栏必须由 NSSplitViewController 管理，才能得到系统的分隔与折叠行为")
    }

    func testWindowIsUsableSize() throws {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        XCTAssertGreaterThanOrEqual(window.minSize.width, 900)
        XCTAssertGreaterThanOrEqual(window.minSize.height, 560)
    }

    func testInspectorSlideToggleAvoidsGridAndTableReloadsWhileKeepingCellsAndAnchor() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("InspectorSlide-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let context = try XCTUnwrap(CGContext(
            data: nil, width: 360, height: 240, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(NSColor.systemTeal.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 360, height: 240))
        let image = try XCTUnwrap(context.makeImage())
        for index in 0..<180 {
            let url = root.appendingPathComponent(String(format: "DSC%05d.JPG", index))
            let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(
                url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(dest, image, nil)
            XCTAssertTrue(CGImageDestinationFinalize(dest))
        }

        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        window.setFrame(NSRect(x: 0, y: 0, width: 1436, height: 820), display: false)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }

        browser.switchMode(.grid)
        browser.open(root)
        let deadline = Date().addingTimeInterval(15)
        while (browser.scanning || browser.session.items.count < 180), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertEqual(browser.session.items.count, 180)
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        window.layoutIfNeeded()

        let grid = browser.gridController
        grid.scrollToOffsetForTesting(900)
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        window.layoutIfNeeded()

        let visibleBefore = grid.visibleIndexesForTesting
        let selectedIndex = visibleBefore[visibleBefore.count / 2]
        browser.session.setSelection(IndexSet(integer: selectedIndex))
        grid.reload()
        window.layoutIfNeeded()

        let clip = try XCTUnwrap(grid.collection.enclosingScrollView?.contentView)
        let initialOffsetY = clip.bounds.minY
        let gridReloadsBaseline = grid.fullReloadCountForTesting

        var frameSamplesMS: [Double] = []
        func sampleTransition(duration: TimeInterval = 0.30, label: String) throws {
            let stop = Date().addingTimeInterval(duration)
            while Date() < stop {
                let t0 = CFAbsoluteTimeGetCurrent()
                window.layoutIfNeeded()
                frameSamplesMS.append((CFAbsoluteTimeGetCurrent() - t0) * 1000)

                XCTAssertEqual(grid.fullReloadCountForTesting, gridReloadsBaseline,
                               "\(label) 动画中间帧不得调用 collection.reloadData() 重建格子树")
                let visible = Set(grid.visibleIndexesForTesting)
                let materialized = Set(grid.cellIndicesForTesting)
                XCTAssertTrue(visible.isSubset(of: materialized),
                              "\(label) 中间帧新露出的行必须同步建出格子：visible=\(visible.sorted()) cells=\(materialized.sorted())")
                if let attr = grid.collection.collectionViewLayout?
                    .layoutAttributesForItem(at: IndexPath(item: selectedIndex, section: 0)) {
                    XCTAssertGreaterThanOrEqual(attr.frame.minY - clip.bounds.minY, clip.contentInsets.top - 1.5,
                                                "\(label) 中间帧选中照片不得滚进顶部工具栏下方盲区")
                    XCTAssertLessThanOrEqual(attr.frame.maxY - clip.bounds.minY,
                                             clip.bounds.height - clip.contentInsets.bottom + 1.5,
                                             "\(label) 中间帧选中照片不得滑出底边")
                }
                RunLoop.main.run(until: Date().addingTimeInterval(0.012))
            }
            window.layoutIfNeeded()
        }

        // 1. 打开右侧栏：200+ 行标签加载后全程 0 次网格 reloadData。
        XCTAssertTrue(browser.inspectorCollapsed)
        browser.toggleInspector()
        try sampleTransition(label: "展开右侧栏")
        XCTAssertFalse(browser.inspectorCollapsed)
        // 等待首次 exiftool（若可用）完成落定，以便验证后续关/开同一文件的 0 重刷行为。
        let metaSettle = Date().addingTimeInterval(3)
        while ExifTool.isAvailable && browser.inspector.rowCountForTesting <= 2 && Date() < metaSettle {
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        }
        let tableReloadsSettled = browser.inspector.tableReloadCountForTesting

        // 2. 关闭右侧栏：全程 0 次网格 reloadData、0 次右侧栏 table.reloadData，且滚动偏移回到原位不累积漂移。
        browser.toggleInspector()
        try sampleTransition(label: "收起右侧栏")
        XCTAssertTrue(browser.inspectorCollapsed)
        XCTAssertEqual(browser.inspector.tableReloadCountForTesting, tableReloadsSettled,
                       "收起右侧栏的过程中不得重刷元数据表格")
        XCTAssertEqual(clip.bounds.minY, initialOffsetY, accuracy: 1.0,
                       "右侧栏一开一关往返后滚动偏移不得累积漂移")

        // 3. 对同一选中照片再次展开右侧栏：直接 0ms 复用现有元数据表，0 次 table.reloadData、0 次网格 reloadData。
        browser.toggleInspector()
        try sampleTransition(label: "再次展开右侧栏")
        XCTAssertFalse(browser.inspectorCollapsed)
        if ExifTool.isAvailable {
            XCTAssertEqual(browser.inspector.tableReloadCountForTesting, tableReloadsSettled,
                           "同一张未改动照片反复打开右侧栏应直接复用现有表格，不得清空重建")
        }

        let sorted = frameSamplesMS.sorted()
        if !sorted.isEmpty {
            let p50 = sorted[sorted.count / 2]
            let p95 = sorted[min(sorted.count - 1, sorted.count * 95 / 100)]
            let maxMS = sorted.last ?? 0
            print(String(format: "INSPECTOR_SLIDE_LAYOUT_MS samples=%d p50=%.3f p95=%.3f max=%.3f",
                         sorted.count, p50, p95, maxMS))
            XCTAssertLessThan(p95, 8.0, "分栏滑入滑出中间帧布局 p95 应落在 120Hz 8.3ms 帧预算内（实测 p95=\(p95)ms）")
        }
    }
}
