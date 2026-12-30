import XCTest
import AppKit
import ImageIO
@testable import PhotoBrowser
@testable import PhotoBrowserCore

/// 缩略图墙的排版规则：**一行几张是用户定的，窗口缩放只改照片大小**。
///
/// 这是苹果相册的语义，也是之前所有"多一列、缝隙不匀、抖一下"的根源——那时档位是像素尺寸，
/// 列数由宽度除出来，窗口一变就变。
final class GridColumnsTests: WallTestCase {

    private func makeWall(width: CGFloat = 1200) throws -> (BrowserController, NSWindow) {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        window.setFrame(NSRect(x: 0, y: 0, width: width, height: 800), display: false)
        window.makeKeyAndOrderFront(nil)
        browser.switchMode(.grid)
        browser.open(library)
        waitForListing(browser)
        window.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        window.layoutIfNeeded()
        return (browser, window)
    }

    /// 12 张照片必须先枚举完，否则墙是空的、没有版面可量。
    private func waitForListing(_ browser: BrowserController) {
        _ = spin(seconds: 20) { !browser.scanning && browser.session.items.count >= 12 }
    }

    private func layout(_ browser: BrowserController) throws -> GridLayout {
        try XCTUnwrap(browser.gridController.collection.collectionViewLayout as? GridLayout)
    }

    /// 四档就是 3/5/7/9；**顺序必须是从多到少**，这样"放大"（rawValue +1）才是 9→7→5→3，
    /// 也就是照片变大。
    func testTiersRunFromNineToOne() {
        XCTAssertEqual(GridZoom.allCases.map(\.columns), [9, 7, 5, 3])
        XCTAssertEqual(GridZoom.allCases.count, 4, "只有四档")
        XCTAssertEqual(GridZoom.allCases.first?.columns, 9, "最左边是 9 张（最小）")
        XCTAssertEqual(GridZoom.allCases.last?.columns, 3, "最右边是 3 张（最大）")
    }

    /// 窗口从一个很窄的宽度拉到一个很宽的宽度，一行始终是同一个张数。
    func testColumnCountSurvivesAnyWindowWidth() throws {
        let (browser, window) = try makeWall()
        defer { window.orderOut(nil) }
        let gallery = browser.gridController

        for zoom in GridZoom.allCases {
            gallery.setZoom(zoom)
            for width in [760.0, 1200.0, 2000.0] as [CGFloat] {
                window.setFrame(NSRect(x: 0, y: 0, width: width, height: 800), display: false)
                window.layoutIfNeeded()
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
                window.layoutIfNeeded()
                let columns = try layout(browser).columns
                XCTAssertEqual(columns, zoom.columns,
                               "\(zoom.title)：窗口拉到 \(Int(width)) 点宽之后一行仍应是 \(zoom.columns) 张")
            }
        }
    }

    /// 同一行里相邻两格的水平间距必须与列数吻合：照片区 = (可用宽 - 缝) / 列数。
    func testPhotoAreaFillsTheRowExactly() throws {
        let (browser, window) = try makeWall()
        defer { window.orderOut(nil) }
        let gallery = browser.gridController
        gallery.setZoom(.five)
        window.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        window.layoutIfNeeded()

        let grid = try layout(browser)
        let collection = gallery.collection
        let frames = rowFrames(in: collection)
        XCTAssertEqual(frames.count, 5, "5 张一行就该排 5 个")
        guard frames.count == 5 else { return }
        let expected = (collection.bounds.width - 2 * grid.sectionInset.left - 4 * grid.gap) / 5
        XCTAssertEqual(grid.photoArea, expected, accuracy: 0.5,
                       "照片区应当正好是 (可用宽 - 缝) / 列数")
        for index in 1..<frames.count {
            XCTAssertEqual(frames[index].minX - frames[index - 1].maxX, grid.gap, accuracy: 0.5,
                           "相邻两格的缝必须等于设定值")
        }
        // 居中：左右留白相等。
        let left = frames[0].minX
        let right = collection.bounds.width - frames[frames.count - 1].maxX
        XCTAssertEqual(left, right, accuracy: 1, "整排必须居中")
    }

    /// ⌘+ / ⌘- 在四档之间走，两端停住，⌘0 回到 5 张。
    func testSteppingStopsAtBothEndsAndResetGoesToFive() throws {
        let (browser, window) = try makeWall()
        defer { window.orderOut(nil) }
        let gallery = browser.gridController

        gallery.setZoom(.nine)
        for _ in 0..<8 { browser.stepZoomForTesting(1) }
        XCTAssertEqual(gallery.zoom, .three, "一直放大必须停在 3 张（照片最大）")
        for _ in 0..<8 { browser.stepZoomForTesting(-1) }
        XCTAssertEqual(gallery.zoom, .nine, "一直缩小必须停在 9 张（照片最小）")

        browser.stepZoomForTesting(0)
        XCTAssertEqual(gallery.zoom, .five, "⌘0 回到 5 张")

        let item = try XCTUnwrap(try XCTUnwrap(browser.toolbarForTesting)
            .items.first { $0.itemIdentifier == .zoomLevel })
        let control = try XCTUnwrap(item as? GlassToolbarItem).control
        XCTAssertEqual(control.segmentCount, 2, "只留一个减号和一个加号")
        gallery.setZoom(.nine)
        browser.syncZoomSelection()
        XCTAssertFalse(control.isEnabled(forSegment: 0), "到 9 张（最小）时减号应当置灰")
        gallery.setZoom(.three)
        browser.syncZoomSelection()
        XCTAssertFalse(control.isEnabled(forSegment: 1), "到 3 张（最大）时加号应当置灰")
    }

    /// 默认在缩略图下方显示文件名，菜单可开关；开启或关闭时切换适应/正方形均不改变行高。
    @MainActor
    func testFilenameCaptionsDefaultOnToggleCleanlyAndKeepFitSquareRowHeightInvariant() throws {
        let previous = BrowserStorage.defaults.object(forKey: MediaGridViewController.showsFilenamesKey)
        BrowserStorage.defaults.removeObject(forKey: MediaGridViewController.showsFilenamesKey)
        defer {
            if let previous {
                BrowserStorage.defaults.set(previous, forKey: MediaGridViewController.showsFilenamesKey)
            } else {
                BrowserStorage.defaults.removeObject(forKey: MediaGridViewController.showsFilenamesKey)
            }
        }

        let (browser, window) = try makeWall()
        defer { window.orderOut(nil) }
        let gallery = browser.gridController
        XCTAssertTrue(gallery.showsFilenames, "默认应在缩略图下方显示文件名")

        let grid = try layout(browser)
        XCTAssertEqual(grid.captionHeight, gallery.zoom.captionHeight)

        let photoIndex = try XCTUnwrap(browser.session.items.firstIndex { !$0.isDirectory })
        let photoItem = try XCTUnwrap(browser.session.item(at: photoIndex))
        let photoCell = try XCTUnwrap(gallery.collection.item(at: IndexPath(item: photoIndex, section: 0)) as? MediaGridItem)
        XCTAssertEqual(photoCell.fileCaptionTextForTesting, photoItem.name,
                       "文件格子下方应展示文件名")

        if let folderIndex = browser.session.items.firstIndex(where: \.isDirectory),
           let folderCell = gallery.collection.item(at: IndexPath(item: folderIndex, section: 0)) as? MediaGridItem {
            XCTAssertEqual(folderCell.fileCaptionTextForTesting, "",
                           "文件夹名字已覆盖在拼贴/图标底部，不在下方重复画第二遍")
        }

        // 开启文件名时切换适应 ↔ 正方形，照片区域仍是正方形且行高一动不动。
        gallery.setStyle(.fit)
        window.layoutIfNeeded()
        let fitHeight = photoCell.view.frame.height
        XCTAssertEqual(photoCell.thumbFrameForTesting.width, photoCell.thumbFrameForTesting.height, accuracy: 0.5)
        gallery.setStyle(.square)
        window.layoutIfNeeded()
        XCTAssertEqual(photoCell.view.frame.height, fitHeight, accuracy: 0.001,
                       "显示文件名时切换正方形与适应也不得改变行高")
        XCTAssertEqual(photoCell.thumbFrameForTesting.width, photoCell.thumbFrameForTesting.height, accuracy: 0.5)

        // 通过菜单动作关闭文件名，再重新打开。
        let menu = AppMenus.make(browser: browser)
        let viewMenu = try XCTUnwrap(menu.items.first { $0.submenu?.title == "显示" }?.submenu)
        let menuItem = try XCTUnwrap(viewMenu.items.first { $0.action == #selector(BrowserController.toggleFilenames) })
        XCTAssertEqual(menuItem.keyEquivalent, "", "菜单项不得添加应用自创快捷键")
        XCTAssertTrue(browser.validateMenuItem(menuItem))
        XCTAssertEqual(menuItem.state, .on)

        browser.toggleFilenames()
        window.layoutIfNeeded()
        XCTAssertFalse(gallery.showsFilenames)
        XCTAssertEqual(grid.captionHeight, 0)
        let refreshedCell = try XCTUnwrap(gallery.collection.item(at: IndexPath(item: photoIndex, section: 0)) as? MediaGridItem)
        XCTAssertEqual(refreshedCell.fileCaptionTextForTesting, "")
        XCTAssertTrue(browser.validateMenuItem(menuItem))
        XCTAssertEqual(menuItem.state, .off)

        browser.toggleFilenames()
        window.layoutIfNeeded()
        XCTAssertTrue(gallery.showsFilenames)
        XCTAssertEqual(grid.captionHeight, gallery.zoom.captionHeight)
    }

    fileprivate func rowFrames(in collection: NSCollectionView) -> [CGRect] {
        guard let layout = collection.collectionViewLayout as? GridLayout else { return [] }
        var frames: [CGRect] = []
        for attribute in layout.layoutAttributesForElements(in: collection.bounds)
        where attribute.representedElementCategory == .item {
            frames.append(attribute.frame)
        }
        frames.sort { left, right in
            left.minY == right.minY ? left.minX < right.minX : left.minY < right.minY
        }
        guard let first = frames.first else { return [] }
        return frames.filter { abs($0.minY - first.minY) < 0.5 }
    }
}

/// 排列方式只改变照片在自己格子里怎么画，绝不改变排版。
final class GridStyleTests: WallTestCase {

    private func makeWall(width: CGFloat = 1200) throws -> (BrowserController, NSWindow) {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        window.setFrame(NSRect(x: 0, y: 0, width: width, height: 800), display: false)
        window.makeKeyAndOrderFront(nil)
        browser.switchMode(.grid)
        browser.open(library)
        waitForListing(browser)
        window.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        window.layoutIfNeeded()
        return (browser, window)
    }

    /// 12 张照片必须先枚举完，否则墙是空的、没有版面可量。
    private func waitForListing(_ browser: BrowserController) {
        _ = spin(seconds: 20) { !browser.scanning && browser.session.items.count >= 12 }
    }

    private func layout(_ browser: BrowserController) throws -> GridLayout {
        try XCTUnwrap(browser.gridController.collection.collectionViewLayout as? GridLayout)
    }

    private func itemFrames(_ browser: BrowserController) throws -> [CGRect] {
        let grid = try layout(browser)
        var frames: [CGRect] = []
        for attribute in grid.layoutAttributesForElements(in: browser.gridController.collection.bounds)
        where attribute.representedElementCategory == .item {
            frames.append(attribute.frame)
        }
        return frames.sorted { $0.minY == $1.minY ? $0.minX < $1.minX : $0.minY < $1.minY }
    }

    /// 切换排列时，每一格的位置和宽度必须逐项相同——只有照片的画法变。
    func testSwitchingStyleDoesNotMoveAnything() throws {
        let (browser, window) = try makeWall()
        defer { window.orderOut(nil) }
        let gallery = browser.gridController

        gallery.setStyle(.fit)
        window.layoutIfNeeded()
        let fit = try itemFrames(browser)
        let fitColumns = try layout(browser).columns

        gallery.setStyle(.square)
        window.layoutIfNeeded()
        let square = try itemFrames(browser)
        let squareColumns = try layout(browser).columns

        XCTAssertEqual(fitColumns, squareColumns, "换排列不能改变一行几张")
        XCTAssertEqual(fit.count, square.count)
        for (a, b) in zip(fit, square) {
            XCTAssertEqual(a.minX, b.minX, accuracy: 0.001, "换排列不能改变水平位置")
            XCTAssertEqual(a.width, b.width, accuracy: 0.001, "换排列不能改变列宽")
            XCTAssertEqual(a.minY, b.minY, accuracy: 0.001, "换排列不能改变纵向位置")
            XCTAssertEqual(a.height, b.height, accuracy: 0.001, "换排列不能改变行高")
        }
    }

    /// 照片区永远是正方形：两种排列的列宽一样，宽度就是把窗口分完的结果。
    func testPhotoAreaIsSquareInBothStyles() throws {
        let (browser, window) = try makeWall()
        defer { window.orderOut(nil) }
        let gallery = browser.gridController
        gallery.setZoom(.five)
        window.layoutIfNeeded()
        let grid = try layout(browser)

        for style in GridStyle.allCases {
            gallery.setStyle(style)
            window.layoutIfNeeded()
            let frames = try itemFrames(browser)
            guard let first = frames.first else { return XCTFail("没排出版面") }
            XCTAssertEqual(first.width, grid.photoArea, accuracy: 0.5,
                           "\(style.title)：格子宽度必须等于照片区边长")
        }
    }

    /// 裁切不是拉伸：非方图的像素比例必须保留。
    func testSquareStyleCropsInsteadOfStretching() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 16, height: 4, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(NSColor.red.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 4))
        let wide = try XCTUnwrap(context.makeImage())

        let frame = CGRect(x: 0, y: 0, width: 100, height: 100)
        let drawn = FolderPreviewProvider.filled(wide, into: frame)
        XCTAssertEqual(drawn.width / drawn.height, 4.0, accuracy: 0.001,
                       "4:1 的图放进正方形格子后仍然是 4:1，不能变成 1:1 的拉扁图")
        XCTAssertEqual(drawn.midX, frame.midX, accuracy: 0.001, "居中裁切")
        XCTAssertEqual(drawn.midY, frame.midY, accuracy: 0.001, "居中裁切")
        XCTAssertGreaterThanOrEqual(drawn.width, frame.width, "长边必须覆盖格子")
        XCTAssertGreaterThanOrEqual(drawn.height, frame.height, "短边也必须覆盖格子")
    }

    /// 正方形模式里照片必须**放大填满格子再裁掉长边**，用真实照片量它在格子里被画到哪。
    func testSquareStyleFillsAndCropsARealPhoto() throws {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        window.setFrame(NSRect(x: 0, y: 0, width: 1200, height: 800), display: false)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }

        let library = FileManager.default.temporaryDirectory
            .appendingPathComponent("GridStyle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: library) }
        for (name, size) in [("wide.jpg", (1600, 800)), ("square.jpg", (900, 900))] {
            let context = try XCTUnwrap(CGContext(data: nil, width: size.0, height: size.1,
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(NSColor.systemTeal.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: size.0, height: size.1))
            let image = try XCTUnwrap(context.makeImage())
            let url = library.appendingPathComponent(name)
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL,
                "public.jpeg" as CFString, 1, nil))
            CGImageDestinationAddImage(destination, image, nil)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
        }

        browser.switchMode(.grid)
        browser.gridController.setZoom(.five)
        browser.open(library)
        var wait = Date().addingTimeInterval(30)
        while browser.scanning || browser.session.items.count < 2, Date() < wait {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        browser.window?.contentView?.layoutSubtreeIfNeeded()
        let gallery = browser.gridController

        func cell(for name: String) throws -> MediaGridItem {
            let index = try XCTUnwrap(browser.session.items.firstIndex { $0.name == name })
            let path = IndexPath(item: index, section: 0)
            var found: MediaGridItem?
            let deadline = Date().addingTimeInterval(20)
            while Date() < deadline {
                browser.window?.contentView?.layoutSubtreeIfNeeded()
                if let current = gallery.collection.item(at: path) as? MediaGridItem,
                   current.drawnPictureFrameForTesting.width > 0,
                   gallery.thumbnails.preview(at: index) != nil {
                    found = current
                    break
                }
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
            return try XCTUnwrap(found, "\(name) 的格子必须先解码出像素")
        }

        gallery.setStyle(.fit)
        browser.window?.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        let fitFrame = try cell(for: "wide.jpg").drawnPictureFrameForTesting
        XCTAssertEqual(fitFrame.width / fitFrame.height, 2.0, accuracy: 0.01,
                       "适应模式：横图保持 2:1，整张放进正方形照片区")

        let cellBefore = try cell(for: "wide.jpg")
        gallery.setStyle(.square)
        browser.window?.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        let cellAfter = try cell(for: "wide.jpg")
        XCTAssertTrue(cellBefore === cellAfter, "切换排列必须原地改画法，不能重建格子")

        let grid = try layout(browser)
        let squareTile = cellAfter.drawnPictureFrameForTesting
        XCTAssertEqual(squareTile.height, grid.photoArea, accuracy: 0.5,
                       "短边（高）必须正好顶满照片区")
        XCTAssertEqual(squareTile.width, grid.photoArea * 2, accuracy: 1,
                       "长边（宽）按原比例撑出去，多出来的部分被裁")
        XCTAssertEqual(squareTile.midX, grid.photoArea / 2, accuracy: 1, "居中裁切")
    }

    /// 工具栏的切换控件必须真的改变排列方式。
    func testToolbarSwitchesTheArrangement() throws {
        let (browser, window) = try makeWall()
        defer { window.orderOut(nil) }
        let item = try XCTUnwrap(try XCTUnwrap(browser.toolbarForTesting)
            .items.first { $0.itemIdentifier == .gridStyle })
        let control = try XCTUnwrap(item as? GlassToolbarItem).control
        XCTAssertEqual(control.segmentCount, GridStyle.allCases.count)
        for style in GridStyle.allCases {
            control.selectedSegment = style.rawValue
            control.sendAction(control.action, to: control.target)
            window.layoutIfNeeded()
            XCTAssertEqual(browser.gridController.style, style)
        }
    }
}

/// 量一量正方形模式的真实缝隙：苹果那种只有一条细缝，而且横竖一致。
final class GridGapProbe: XCTestCase {
    func testSquareGapsAreTinyAndEven() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("GapProbe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for index in 0..<12 {
            let url = root.appendingPathComponent("p\(index).jpg")
            let context = try XCTUnwrap(CGContext(data: nil, width: 400, height: 300, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(NSColor.systemPink.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
            let image = try XCTUnwrap(context.makeImage())
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL,
                "public.jpeg" as CFString, 1, nil))
            CGImageDestinationAddImage(destination, image, nil)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
        }

        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        window.setFrame(NSRect(x: 0, y: 0, width: 1200, height: 800), display: false)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        browser.switchMode(.grid)
        browser.open(root)
        var wait = Date().addingTimeInterval(20)
        while browser.scanning || browser.session.items.count < 12, Date() < wait {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        browser.gridController.setStyle(.square)
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))

        let collection = browser.gridController.collection
        let layout = try XCTUnwrap(collection.collectionViewLayout)
        let attributes = layout.layoutAttributesForElements(in: collection.bounds)
        var frames: [CGRect] = []
        for attribute in attributes where attribute.representedElementCategory == .item {
            frames.append(attribute.frame)
        }
        frames.sort { left, right in
            left.minY == right.minY ? left.minX < right.minX : left.minY < right.minY
        }
        guard frames.count >= 3 else { return XCTFail("没排出版面") }
        let firstRowY = frames[0].minY
        let row = frames.filter { abs($0.minY - firstRowY) < 0.5 }
        let rowText: [String] = row.map { "(\($0.minX),\($0.minY),\($0.width)x\($0.height))" }
        print("GAP row=" + rowText.joined(separator: " "))
        print("GAP all=" + frames.prefix(9).map { "(\($0.minX),\($0.minY))" }.joined(separator: " "))
        print("GAP collectionWidth=\(collection.bounds.width) clipWidth=\(collection.enclosingScrollView?.contentView.bounds.width ?? -1)")
        if row.count >= 2 {
            print("GAP horizontal=\(row[1].minX - row[0].maxX)")
        }
        if let nextRow = frames.first(where: { $0.minY > firstRowY + 0.5 }) {
            print("GAP vertical=\(nextRow.minY - row[0].maxY)")
        }
        if let flow = layout as? GridLayout {
            print("GAP columns=\(flow.columns) gap=\(flow.gap) photoArea=\(flow.photoArea) inset=\(flow.sectionInset)")
        }

        // 整排照片必须在窗口里居中：左右留白相等，而不是全部堆在左边。
        if let leftMost = frames.map(\.minX).min(), let rightMost = frames.map(\.maxX).max() {
            let leftMargin = leftMost
            let rightMargin = collection.bounds.width - rightMost
            print("GAP margins left=\(leftMargin) right=\(rightMargin) width=\(collection.bounds.width)")
            XCTAssertEqual(leftMargin, rightMargin, accuracy: 2,
                           "照片必须居中：左 \(leftMargin)、右 \(rightMargin)")
            // 居中的代价是左右各留一点：只要不超过"一格"，看起来就是居中的，不是靠左。
            let area = (layout as? GridLayout)?.photoArea ?? 0
            XCTAssertLessThan(rightMargin, area, "右侧留白不该超过一格宽（现在 \(rightMargin)）")
        }

        // 断言：横缝和竖缝都要很小，而且彼此接近。
        if row.count >= 2, let nextRow = frames.first(where: { $0.minY > firstRowY + 0.5 }) {
            let horizontal = row[1].minX - row[0].maxX
            let vertical = nextRow.minY - row[0].maxY
            XCTAssertEqual(horizontal, vertical, accuracy: 0.5,
                           "横竖缝隙必须一样宽（现在 \(horizontal) / \(vertical)）")
            let gapSetting = browser.gridController.zoom.gap
            XCTAssertEqual(horizontal, gapSetting, accuracy: 0.6,
                           "缝隙应当正好是档位设定的 \(gapSetting) 点（现在 \(horizontal)）")
            let area = (layout as? GridLayout)?.photoArea ?? 0
            XCTAssertLessThan(gapSetting, area * 0.15,
                              "缝要明显小于照片，不然网格被切碎（缝 \(gapSetting)，照片 \(area)）")
        }
    }
}

final class GridMotionRegressionTests: WallTestCase {
    func testSelectionOutlineFollowsPortraitAndLandscapeThroughCropAnimation() throws {
        for dimensions in [(120, 300), (300, 120)] {
            let context = try XCTUnwrap(CGContext(data: nil, width: dimensions.0, height: dimensions.1,
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 300),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            let preview = FillImageView(frame: CGRect(x: 0, y: 0, width: 300, height: 300))
            window.contentView = preview; window.makeKeyAndOrderFront(nil)
            defer { window.orderOut(nil) }
            preview.image = try XCTUnwrap(context.makeImage())
            preview.setOutline(selected: true, folder: false)
            preview.layoutSubtreeIfNeeded()
            XCTAssertEqual(preview.outlineFrame, preview.drawnPictureFrame)
            for square in [true, false, true, false] {
                preview.beginTransition(); preview.fillsTile = square
                for _ in 0..<8 {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                    let picture = preview.presentedPictureFrame.intersection(preview.bounds)
                    let outline = preview.presentedOutlineFrame
                    XCTAssertEqual(outline.minX, picture.minX, accuracy: 1)
                    XCTAssertEqual(outline.minY, picture.minY, accuracy: 1)
                    XCTAssertEqual(outline.width, picture.width, accuracy: 1)
                    XCTAssertEqual(outline.height, picture.height, accuracy: 1)
                }
            }
        }
    }

    func testCropHasIntermediatePixelsAndCanReverse() throws {
        let preview = try PreviewDecoder.decode(url: library.appendingPathComponent("Photo1.jpg"), maxPixelSize: 512)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let image = FillImageView(frame: CGRect(x: 0, y: 0, width: 300, height: 300))
        window.contentView = image; window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        image.image = preview.image; image.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let start = image.drawnPictureFrame
        image.beginTransition(); image.fillsTile = true
        let target = image.drawnPictureFrame
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        let middle = image.presentedPictureFrame
        XCTAssertGreaterThan(middle.width, start.width + 1)
        XCTAssertLessThan(middle.width, target.width - 1)
        XCTAssertEqual(middle.width / middle.height, 1.5, accuracy: 0.01)
        image.beginTransition(); image.fillsTile = false
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(image.presentedPictureFrame.width, start.width, accuracy: 0.5)
    }

    /// 2026-12-25 用户录屏明确更改缩略图档位（− / +）交互标准：
    /// 对齐苹果相册，切换列数档位时不再让跨行照片做斜向位移飞跃（"不要飞来飞去"），
    /// 而是同一帧完成新布局与锚点落定，对视口执行原地交叉淡入淡出（`CATransition.fade`），且快速连切准确落定在最新档位。
    func testZoomAnimatesCellsAndRapidChangesFinishAtLatestLayout() throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        window.setFrame(CGRect(x: 0, y: 0, width: 1200, height: 800), display: false)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        browser.switchMode(.grid); browser.open(library)
        XCTAssertTrue(spin { !browser.scanning && browser.session.items.count >= 12 })
        let grid = browser.gridController
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        let cell = try XCTUnwrap(grid.collection.item(at: IndexPath(item: 1, section: 0)))
        let start = cell.view.layer?.presentation()?.frame ?? cell.view.frame
        grid.setZoom(.three)
        XCTAssertFalse(grid.isTransitioning)
        XCTAssertTrue(grid.hasActiveZoomTransitionForTesting, "切换档位应挂载苹果相册式的视口原地交叉淡入淡出过渡")
        RunLoop.main.run(until: Date().addingTimeInterval(0.06))
        let target = try XCTUnwrap(grid.collection.collectionViewLayout?.layoutAttributesForItem(at: IndexPath(item: 1, section: 0))).frame
        let currentCell = try XCTUnwrap(grid.collection.item(at: IndexPath(item: 1, section: 0)))
        let middle = currentCell.view.layer?.presentation()?.frame ?? currentCell.view.frame
        print("MOTION start=\(start) middle=\(middle) target=\(target) activeFade=\(grid.hasActiveZoomTransitionForTesting)")
        XCTAssertGreaterThan(target.width, start.width + 1)
        XCTAssertEqual(middle.minX, target.minX, accuracy: 0.5, "档位淡入淡出期间格子直接就位，不得跨列斜向乱飞")
        XCTAssertEqual(middle.minY, target.minY, accuracy: 0.5, "档位淡入淡出期间格子直接就位，不得跨行斜向乱飞")
        XCTAssertEqual(middle.width, target.width, accuracy: 0.5)
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        XCTAssertFalse(grid.hasActiveZoomTransitionForTesting, "淡入淡出过渡结束后应自动清理图层动画")
        grid.setZoom(.nine); grid.setStyle(.square); grid.setZoom(.seven)
        XCTAssertTrue(spin { !grid.isTransitioning })
        XCTAssertEqual((grid.collection.collectionViewLayout as? GridLayout)?.columns, 7)
        XCTAssertEqual((grid.collection.collectionViewLayout as? GridLayout)?.captionHeight, grid.effectiveCaptionHeight)
    }
}

private final class LargeGridDataSource: NSObject, NSCollectionViewDataSource {
    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { 100_000 }
    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem { NSCollectionViewItem() }
}

extension GridMotionRegressionTests {
    func testHundredThousandItemsOnlyBuildVisibleRowAttributes() throws {
        let dataSource = LargeGridDataSource()
        let collection = NSCollectionView(frame: CGRect(x: 0, y: 0, width: 1200, height: 800))
        let layout = GridLayout()
        collection.dataSource = dataSource; collection.collectionViewLayout = layout
        collection.reloadData(); layout.prepare()
        let anchor = try XCTUnwrap(layout.layoutAttributesForItem(at: IndexPath(item: 90_000, section: 0)))
        let viewport = CGRect(x: 0, y: anchor.frame.minY, width: 1200, height: 800)
        let start = CACurrentMediaTime()
        for _ in 0..<1000 {
            layout.prepare()
            let visible = layout.layoutAttributesForElements(in: viewport)
            XCTAssertLessThan(visible.count, 30)
            XCTAssertEqual(visible.first?.indexPath?.item, 90_000)
        }
        print(String(format: "GRID_100K 1000 layout+viewport queries MS=%.2f", (CACurrentMediaTime() - start) * 1000))
    }
}

final class FilterViewportTests: WallTestCase {
    /// 小图只作排列夹具。五列 48 行，筛选后剩 24 行，沿用旧偏移会直接落到底部。
    private func pairedWall(first: Int = 155) throws -> BrowserController {
        let folder = root.appendingPathComponent("Pairs", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let bytes = try Data(contentsOf: writeJPEG(root.appendingPathComponent("seed.jpg"), width: 96, height: 64))
        for i in 0..<120 {
            for ext in ["DNG", "JPG"] {
                try bytes.write(to: folder.appendingPathComponent("Frame\(i).\(ext)"))
            }
        }
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        window.setFrame(NSRect(x: 0, y: 0, width: 1110, height: 650), display: false)
        window.makeKeyAndOrderFront(nil)
        addTeardownBlock { window.orderOut(nil) }
        browser.open(folder)
        XCTAssertTrue(spin { !browser.scanning && browser.session.items.count == 240 })
        window.layoutIfNeeded()
        XCTAssertEqual(browser.gridController.zoom.columns, 5)
        try scroll(browser, first: first)
        return browser
    }

    private func scroll(_ browser: BrowserController, first: Int) throws {
        let grid = browser.gridController
        let path = IndexPath(item: first, section: 0)
        let row = try XCTUnwrap(grid.collection.collectionViewLayout?.layoutAttributesForItem(at: path))
        grid.collection.scrollToItems(at: [path], scrollPosition: .top)
        grid.scrollToOffsetForTesting(row.frame.minY + 18)
        XCTAssertTrue(spin {
            grid.visibleIndexes.first == first && grid.collection.item(at: path) != nil
        }, "用户滚动后必须先到达目标行")
    }

    private func screenY(_ browser: BrowserController, at index: Int) throws -> CGFloat {
        let collection = browser.gridController.collection
        let path = IndexPath(item: index, section: 0)
        let row = try XCTUnwrap(collection.collectionViewLayout?.layoutAttributesForItem(at: path))
        let clip = try XCTUnwrap(collection.enclosingScrollView?.contentView)
        return row.frame.minY - clip.bounds.minY - clip.contentInsets.top
    }

    private func checkAnchor(_ browser: BrowserController, url: URL, y: CGFloat) throws {
        let grid = browser.gridController
        let index = try XCTUnwrap(browser.session.index(of: url))
        let path = IndexPath(item: index, section: 0)
        // 同步检查位置，再抽查中途和落定后的真实格子，防止只挪动布局留下旧缩略图。
        for delay in [0.0, 0.025, 0.06, 0.18] {
            if delay > 0 { RunLoop.main.run(until: Date().addingTimeInterval(delay)) }
            browser.window?.layoutIfNeeded()
            XCTAssertEqual(try screenY(browser, at: index), y, accuracy: 1, url.lastPathComponent)
            XCTAssertTrue(grid.visibleIndexes.contains(index))
            if delay == 0 { continue }
            let cell = try XCTUnwrap(grid.collection.item(at: path) as? MediaGridItem)
            XCTAssertEqual(cell.representedURL, url)
            let shown = cell.view.layer?.presentation()?.frame ?? cell.view.frame
            let expected = try XCTUnwrap(grid.collection.collectionViewLayout?.layoutAttributesForItem(at: path))
            XCTAssertEqual(shown.minY, expected.frame.minY, accuracy: 1)
        }
    }

    func testVisibleSelectionStaysPutAndUserScrollOverridesItWhenClearing() throws {
        let browser = try pairedWall()
        let session = browser.session
        // 原图在顶行下方两行，筛完只隔一行，可以区分选中项和顶行两种锚定。
        session.select(index: 167)
        let selected = try XCTUnwrap(session.currentURL)
        XCTAssertEqual(selected.pathExtension, "JPG")
        let y = try screenY(browser, at: 167)
        session.selectedExtensions = ["jpg"]
        XCTAssertEqual(session.items.count, 120)
        try checkAnchor(browser, url: selected, y: y)
        XCTAssertEqual(session.currentURL, selected)

        try scroll(browser, first: 35)
        let top = session.items[35].url
        let movedY = try screenY(browser, at: 35)
        session.selectedExtensions = []
        try checkAnchor(browser, url: top, y: movedY)
        XCTAssertEqual(session.currentURL, selected)
    }

    func testRemovedSelectionUsesSameStemWithoutSelectingIt() throws {
        let browser = try pairedWall(first: 150)
        let session = browser.session
        session.select(index: 160)
        let raw = try XCTUnwrap(session.currentURL)
        XCTAssertEqual(raw.pathExtension, "DNG")
        let y = try screenY(browser, at: 160)
        session.selectedExtensions = ["jpg"]
        try checkAnchor(browser, url: raw.deletingPathExtension().appendingPathExtension("JPG"), y: y)
        XCTAssertTrue(session.selection.isEmpty)
    }

    func testSearchWithEmptyResultRestoresUnselectedTopRow() throws {
        let browser = try pairedWall()
        let session = browser.session
        XCTAssertTrue(session.selection.isEmpty)
        let top = session.items[155].url
        let y = try screenY(browser, at: 155)
        session.searchText = "no-such-photo"
        XCTAssertTrue(session.items.isEmpty)
        browser.window?.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        session.searchText = ""
        try checkAnchor(browser, url: top, y: y)
        session.searchText = ".JPG"
        XCTAssertEqual(session.items.count, 120)
        try checkAnchor(browser, url: top, y: y)
        session.searchText = ""
        try checkAnchor(browser, url: top, y: y)
        XCTAssertTrue(session.selection.isEmpty)
    }

    func testMetadataFilterAndLaterMatchesKeepTheSelectedFileInPlace() throws {
        let browser = try pairedWall()
        let session = browser.session
        XCTAssertTrue(spin { !session.photoCatalog.loadingCache })
        let photos = session.items
        let info = PhotoMetadata(camera: "Alpha", lens: "35 mm", date: "2026-07-25", inspected: true)
        for i in photos.indices where !i.isMultiple(of: 2) && i > 20 {
            session.mergeMetadata(info, for: photos[i])
        }
        session.select(index: 167)
        let selected = photos[167].url
        let y = try screenY(browser, at: 167)
        session.filters = PhotoFilters(cameras: ["Alpha"], lenses: ["35 mm"], dates: ["2026-07-25"])
        XCTAssertEqual(session.items.count, 110)
        try checkAnchor(browser, url: selected, y: y)

        // 补读找到排在当前照片之前的项目，文件位置保持不变。
        for i in stride(from: 1, through: 19, by: 2) {
            session.mergeMetadata(info, for: photos[i])
        }
        XCTAssertTrue(spin { session.items.count == 120 })
        try checkAnchor(browser, url: selected, y: y)
        XCTAssertEqual(session.currentURL, selected)
    }
}
