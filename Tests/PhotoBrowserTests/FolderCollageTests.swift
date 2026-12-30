import XCTest
import AppKit
@testable import PhotoBrowser
@testable import PhotoBrowserCore

/// 目录里有图片时，文件夹格子显示成里面随机四张图的拼贴——而不是一排长得一样的灰格子。
final class FolderCollageTests: WallTestCase {

    func testFolderCaptionContrastSurvivesPreviewAndCellReuse() throws {
        let cell = MediaGridItem()
        cell.loadView()
        cell.view.frame = NSRect(x: 0, y: 0, width: 180, height: 180)
        func folder(_ name: String) -> MediaItem {
            MediaItem(url: root.appendingPathComponent(name), name: name, kind: .other,
                      isDirectory: true, size: 0, modified: Date(), created: Date(), fileID: 0)
        }
        cell.applyMetrics(.five, style: .fit, photoArea: 180)
        cell.configure(item: folder("Trip"), thumbnail: nil)
        XCTAssertEqual(cell.folderCaptionColorForTesting, NSColor.labelColor)
        XCTAssertFalse(cell.folderCaptionShadeVisibleForTesting)
        let image = try PreviewDecoder.decode(url: library.appendingPathComponent("Photo1.jpg"), maxPixelSize: 64).image
        cell.applyFolderPreview(image)
        XCTAssertEqual(cell.folderCaptionColorForTesting, NSColor.white)
        XCTAssertTrue(cell.folderCaptionShadeVisibleForTesting)
        cell.applyMetrics(.seven, style: .square, photoArea: 140)
        XCTAssertTrue(cell.folderCaptionShadeVisibleForTesting)
        cell.configure(item: folder("Empty"), thumbnail: nil)
        XCTAssertEqual(cell.folderCaptionColorForTesting, NSColor.labelColor,
                       "复用到空文件夹时不能残留照片上的白字")
        XCTAssertFalse(cell.folderCaptionShadeVisibleForTesting)
        XCTAssertNil(cell.folderPreviewImage)
    }

    /// 三个子目录：两个有照片，一个是空的。
    private func makeFolderWithSubfolders() throws -> URL {
        let parent = root.appendingPathComponent("Albums", isDirectory: true)
        for name in ["Trip", "Party"] {
            let album = parent.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: album, withIntermediateDirectories: true)
            for number in 0..<6 {
                try writeJPEG(album.appendingPathComponent("p\(number).jpg"), number: number + 3)
            }
        }
        try fm.createDirectory(at: parent.appendingPathComponent("Empty", isDirectory: true),
                               withIntermediateDirectories: true)
        return parent
    }

    @MainActor
    func testHardRefreshReplacesCollageEvenWhenDirectoryVersionIsUnchanged() throws {
        let parent = try makeFolderWithSubfolders()
        let browser = BrowserController()
        browser.showWindow(nil)
        defer { browser.window?.orderOut(nil) }
        browser.open(parent)
        XCTAssertTrue(spin { !browser.scanning && browser.session.items.count == 3 })
        browser.window?.layoutIfNeeded()
        let grid = browser.gridController
        let row = try XCTUnwrap(browser.session.items.firstIndex { $0.name == "Trip" })
        XCTAssertTrue(spin { grid.folderPreviewForTesting(at: row) != nil })
        let old = try XCTUnwrap(grid.folderPreviewForTesting(at: row))
        let folder = browser.session.items[row]
        let oldColor = try XCTUnwrap(averageOfQuadrant(old, column: 0, row: 0))
        for i in 0..<6 {
            try writeJPEG(folder.url.appendingPathComponent("p\(i).jpg"), number: 0)
        }
        try fm.setAttributes([.modificationDate: folder.modified], ofItemAtPath: folder.url.path)
        browser.performHardRefresh(parent)
        XCTAssertTrue(spin { !browser.scanning && grid.folderPreviewForTesting(at: row).map { $0 !== old } == true })
        let updated = try XCTUnwrap(grid.folderPreviewForTesting(at: row))
        let color = try XCTUnwrap(averageOfQuadrant(updated, column: 0, row: 0))
        XCTAssertGreaterThan(color.red - color.green, oldColor.red - oldColor.green + 10)
        XCTAssertEqual(folder.modifiedInterval, browser.session.items[row].modifiedInterval, accuracy: 0.000001)
    }

    func testFolderTileShowsACollageOfItsOwnPictures() throws {
        let parent = try makeFolderWithSubfolders()
        let browser = BrowserController()
        browser.showWindow(nil)
        defer { browser.window?.orderOut(nil) }
        browser.switchMode(.grid)
        browser.open(parent)
        XCTAssertTrue(spin(seconds: 30) { !browser.scanning && browser.session.items.count == 3 },
                      "父目录必须先枚举出三个子目录")

        let gallery = browser.gridController
        // 有真实尺寸的窗口，collection view 才会生成格子。
        browser.window?.setFrame(NSRect(x: 0, y: 0, width: 1200, height: 800), display: false)
        browser.window?.makeKeyAndOrderFront(nil)
        browser.window?.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        browser.window?.contentView?.layoutSubtreeIfNeeded()
        let albumIndex = try XCTUnwrap(browser.session.items.firstIndex { $0.name == "Trip" })
        let emptyIndex = try XCTUnwrap(browser.session.items.firstIndex { $0.name == "Empty" })

        // 拼贴是异步生成的：列出子目录、解四张小图、画成一张。
        XCTAssertTrue(spin(seconds: 30) { gallery.folderPreviewForTesting(at: albumIndex) != nil },
                      "有照片的文件夹格子必须拿到拼贴")
        let collage = try XCTUnwrap(gallery.folderPreviewForTesting(at: albumIndex))
        XCTAssertEqual(collage.width, collage.height, "拼贴是 2×2 的方图")
        XCTAssertGreaterThan(collage.width, 64)

        // 空目录不该编出一张拼贴来。
        let emptyDeadline = Date().addingTimeInterval(4)
        while Date() < emptyDeadline { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
        XCTAssertNil(gallery.folderPreviewForTesting(at: emptyIndex),
                     "空文件夹没有照片，格子只能是文件夹图标")
    }

    /// 拼贴里的四张图必须保持各自比例：非方图只裁长边，不能压成方的。
    func testCollagePicturesAreCroppedNotSquashed() throws {
        let parent = root.appendingPathComponent("Mixed", isDirectory: true)
        let album = parent.appendingPathComponent("Album", isDirectory: true)
        try fm.createDirectory(at: album, withIntermediateDirectories: true)
        // 一张横的、一张竖的、两张方的：四张都不是方的，最能暴露拉伸。
        try writeJPEG(album.appendingPathComponent("wide.jpg"), width: 1600, height: 400, number: 1)
        try writeJPEG(album.appendingPathComponent("tall.jpg"), width: 400, height: 1600, number: 2)
        try writeJPEG(album.appendingPathComponent("a.jpg"), width: 900, height: 900, number: 3)
        try writeJPEG(album.appendingPathComponent("b.jpg"), width: 900, height: 900, number: 4)

        let browser = BrowserController()
        browser.showWindow(nil)
        defer { browser.window?.orderOut(nil) }
        browser.switchMode(.grid)
        browser.open(parent)
        XCTAssertTrue(spin(seconds: 30) { !browser.scanning && browser.session.items.count == 1 })
        browser.window?.setFrame(NSRect(x: 0, y: 0, width: 1200, height: 800), display: false)
        browser.window?.makeKeyAndOrderFront(nil)
        browser.window?.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))

        let gallery = browser.gridController
        XCTAssertTrue(spin(seconds: 30) { gallery.folderPreviewForTesting(at: 0) != nil },
                      "这个文件夹有照片，格子必须拿到拼贴")
        let collage = try XCTUnwrap(gallery.folderPreviewForTesting(at: 0))
        XCTAssertEqual(collage.width, collage.height, "拼贴本身是方的")

        // 横图那一格：横图被居中裁切，所以上下应该各有一条真实内容，而不是整格都是同一种
        // "被拉扁"的颜色。用像素差异来判断：拉扁会让整格颜色接近纯色块。
        let quadrant = try XCTUnwrap(sample(collage, column: 0, row: 0))
        XCTAssertGreaterThan(quadrant.distinctColors, 1,
                             "横图那一格必须有内容，而不是一块被拉扁的纯色")
    }

    /// 取拼贴里某一格的像素，数一下有多少种明显不同的颜色。
    private func sample(_ image: CGImage, column: Int, row: Int) -> (distinctColors: Int, brightness: Double)? {
        let side = image.width / 2
        guard side > 0, let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: -CGFloat(column * side), y: -CGFloat(row * side),
                                       width: CGFloat(image.width), height: CGFloat(image.height)))
        guard let data = context.data else { return nil }
        let bytes = data.bindMemory(to: UInt8.self, capacity: side * side * 4)
        var seen = Set<Int>()
        var total = 0.0
        for index in stride(from: 0, to: side * side * 4, by: 4) {
            let r = Int(bytes[index]), g = Int(bytes[index + 1]), b = Int(bytes[index + 2])
            // 量化到 16 级，忽略压缩噪声。
            seen.insert((r / 16) << 8 | (g / 16) << 4 | (b / 16))
            total += Double(r + g + b) / 3
        }
        return (seen.count, total / Double(side * side))
    }

    /// 拼贴必须是整齐的 2×2：四张图各占四分之一，不能出现"上面两张占 75%、下面两张只剩一条"。
    ///
    /// 做法：四个源文件填四种颜色，然后按水平带检查拼贴——上半是前两张的颜色，下半是后两张。
    func testCollageIsAnEvenTwoByTwo() throws {
        let parent = root.appendingPathComponent("Grid2x2", isDirectory: true)
        let album = parent.appendingPathComponent("Album", isDirectory: true)
        try fm.createDirectory(at: album, withIntermediateDirectories: true)
        let colors: [NSColor] = [.red, .green, .blue, .yellow]
        for (index, color) in colors.enumerated() {
            let url = album.appendingPathComponent("p\(index).jpg")
            let context = try XCTUnwrap(CGContext(data: nil, width: 800, height: 800,
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(color.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: 800, height: 800))
            let image = try XCTUnwrap(context.makeImage())
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL,
                "public.jpeg" as CFString, 1, nil))
            CGImageDestinationAddImage(destination, image, [
                kCGImageDestinationLossyCompressionQuality: 1.0
            ] as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
        }

        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        window.setFrame(NSRect(x: 0, y: 0, width: 1200, height: 800), display: false)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        browser.switchMode(.grid)
        browser.gridController.setZoom(.five)
        browser.open(parent)
        XCTAssertTrue(spin(seconds: 30) { !browser.scanning && browser.session.items.count == 1 })
        window.contentView?.layoutSubtreeIfNeeded()

        let gallery = browser.gridController
        XCTAssertTrue(spin(seconds: 30) { gallery.folderPreviewForTesting(at: 0) != nil })
        let collage = try XCTUnwrap(gallery.folderPreviewForTesting(at: 0))
        XCTAssertEqual(collage.width, collage.height, "拼贴必须是正方形")

        // 四个象限各自的主色必须来自四张不同的源图。
        var quadrantColors: [(Double, Double, Double)] = []
        for row in 0..<2 {
            for column in 0..<2 {
                quadrantColors.append(try XCTUnwrap(averageOfQuadrant(collage, column: column, row: row)))
            }
        }
        print("TWOX2 quadrants=" + quadrantColors.map {
            "(\(Int($0.0)),\(Int($0.1)),\(Int($0.2)))"
        }.joined(separator: " "))
        // 每个象限都要"有颜色"，不能是空白：最强的通道必须明显压过最弱的。
        for (index, color) in quadrantColors.enumerated() {
            let maxChannel = max(color.0, color.1, color.2)
            let minChannel = min(color.0, color.1, color.2)
            XCTAssertGreaterThan(maxChannel, 60, "第 \(index) 个象限不该是空白（\(color)）")
            XCTAssertGreaterThan(maxChannel - minChannel, 40,
                                 "第 \(index) 个象限应当是一张单色照片（\(color)）")
        }
        // 上下两半必须都由两张不同的图组成，而不是整块同色。
        XCTAssertGreaterThan(abs(quadrantColors[0].0 - quadrantColors[1].0)
                             + abs(quadrantColors[0].1 - quadrantColors[1].1)
                             + abs(quadrantColors[0].2 - quadrantColors[1].2), 40,
                             "同一行左右两格应当是两张不同的照片")
        XCTAssertGreaterThan(abs(quadrantColors[0].0 - quadrantColors[2].0)
                             + abs(quadrantColors[0].1 - quadrantColors[2].1)
                             + abs(quadrantColors[0].2 - quadrantColors[2].2), 40,
                             "上下两行应当是不同的照片")
    }

    /// 量一下拼贴的像素够不够：4 张拼成一张，每张至少要有"显示出来的那一格"那么大，
    /// 否则就是放大糊图。这一条把之前固定的 160px 拼贴钉出来。
    func testCollagePixelsCoverTheDisplayedTile() throws {
        let parent = root.appendingPathComponent("Sharp", isDirectory: true)
        let album = parent.appendingPathComponent("Album", isDirectory: true)
        try fm.createDirectory(at: album, withIntermediateDirectories: true)
        // 大图，保证解码端有足够像素可用。
        for number in 0..<4 {
            try writeJPEG(album.appendingPathComponent("p\(number).jpg"), width: 2400, height: 1600, number: number)
        }

        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        window.setFrame(NSRect(x: 0, y: 0, width: 1600, height: 1000), display: false)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        browser.switchMode(.grid)
        browser.gridController.setZoom(.three)
        browser.open(parent)
        XCTAssertTrue(spin(seconds: 30) { !browser.scanning && browser.session.items.count == 1 })
        window.contentView?.layoutSubtreeIfNeeded()

        let gallery = browser.gridController
        XCTAssertTrue(spin(seconds: 30) { gallery.folderPreviewForTesting(at: 0) != nil },
                      "文件夹格子必须拿到拼贴")
        let collage = try XCTUnwrap(gallery.folderPreviewForTesting(at: 0))
        let layout = try XCTUnwrap(gallery.collection.collectionViewLayout as? GridLayout)
        let scale = window.backingScaleFactor
        let needed = layout.photoArea * scale / 2
        let quadrant = CGFloat(collage.width) / 2
        print("SHARP columns=\(layout.columns) photoArea=\(layout.photoArea) scale=\(scale) "
            + "neededPerQuadrant=\(needed) collageWidth=\(collage.width) quadrant=\(quadrant)")
        XCTAssertGreaterThanOrEqual(quadrant * 1.05, needed,
                                    "拼贴每一格的像素（\(quadrant)）必须够这块格子用（需要 \(needed)），否则就是放大糊图")
    }

    /// 切换档位不该把拼贴弄丢：它跟着格子走，不跟着缩略图管线走。
    func testCollageSurvivesADensityChange() throws {
        let parent = try makeFolderWithSubfolders()
        let browser = BrowserController()
        browser.showWindow(nil)
        defer { browser.window?.orderOut(nil) }
        browser.switchMode(.grid)
        browser.open(parent)
        XCTAssertTrue(spin(seconds: 30) { !browser.scanning && browser.session.items.count == 3 })
        let gallery = browser.gridController
        browser.window?.setFrame(NSRect(x: 0, y: 0, width: 1200, height: 800), display: false)
        browser.window?.makeKeyAndOrderFront(nil)
        browser.window?.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        let albumIndex = try XCTUnwrap(browser.session.items.firstIndex { $0.name == "Trip" })
        XCTAssertTrue(spin(seconds: 30) { gallery.folderPreviewForTesting(at: albumIndex) != nil })

        for zoom in GridZoom.allCases {
            gallery.setZoom(zoom)
            browser.window?.contentView?.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            XCTAssertNotNil(gallery.folderPreviewForTesting(at: albumIndex),
                            "\(zoom.title) 档下文件夹拼贴不该消失")
        }
    }
}

/// 换目录之后，墙上的文件夹格子不能还留着上一个目录的拼贴。
final class FolderCollageRefreshTests: WallTestCase {
    func testNewerFolderDateWinsOverFreshFullListingAndEmptyCollage() throws {
        let cache = DirectoryIndexCache(root: root.appendingPathComponent("Index"), persistsToDisk: false)
        let items = try MediaEnumerator.scan(library)
        let entry = DirectoryIndexCache.prepareEntry(items, for: library, volume: .local)
        cache.store(entry)
        XCTAssertEqual(cache.cachedFolderSample(for: library, directoryModified: entry.directoryModified)?.count, 8)
        XCTAssertNil(cache.cachedFolderSample(for: library, directoryModified: entry.directoryModified + 0.0005))

        let provider = FolderPreviewProvider(diskCache: ThumbnailCache(root: root.appendingPathComponent("Cache")))
        let folder = library.appendingPathComponent("folder.jpg", isDirectory: true)
        var empty = false
        provider.request(folder: folder, quadrant: 256, folderModified: 1) { empty = $0 == nil }
        XCTAssertTrue(spin { empty })
        try writeJPEG(folder.appendingPathComponent("new.jpg"), width: 90, height: 50)
        var hasPhoto = false
        provider.request(folder: folder, quadrant: 256, folderModified: 2) { hasPhoto = $0?.imageCount == 1 }
        XCTAssertTrue(spin(seconds: 2) { hasPhoto })
        XCTAssertNil(provider.cachedPreview(folder: folder, quadrant: 256, folderModified: 3))
        XCTAssertEqual(provider.scans, 2)
    }

    func testFolderInvalidationWhileScanningRejectsOldCallback() throws {
        let first = expectation(description: "started")
        let resume = DispatchSemaphore(value: 0)
        let folder = library!
        let provider = FolderPreviewProvider(scan: { _ in
            first.fulfill()
            _ = resume.wait(timeout: .now() + 3)
            return []
        })
        provider.request(folder: folder, quadrant: 256, folderModified: 1) { _ in XCTFail("旧读取不能交付") }
        wait(for: [first], timeout: 2)
        provider.invalidate([folder])
        resume.signal()
        XCTAssertTrue(spin { provider.scans == 1 })
        XCTAssertEqual(provider.pendingCountForTesting, 0)
    }

    private func makeParent(_ name: String, folderNames: [String], color: NSColor) throws -> URL {
        let parent = root.appendingPathComponent(name, isDirectory: true)
        for folder in folderNames {
            let album = parent.appendingPathComponent(folder, isDirectory: true)
            try fm.createDirectory(at: album, withIntermediateDirectories: true)
            for number in 0..<4 {
                let url = album.appendingPathComponent("p\(number).jpg")
                let context = try XCTUnwrap(CGContext(data: nil, width: 400, height: 400,
                    bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.setFillColor(color.cgColor)
                context.fill(CGRect(x: 0, y: 0, width: 400, height: 400))
                let image = try XCTUnwrap(context.makeImage())
                let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL,
                    "public.jpeg" as CFString, 1, nil))
                CGImageDestinationAddImage(destination, image, [
                    kCGImageDestinationLossyCompressionQuality: 1.0
                ] as CFDictionary)
                XCTAssertTrue(CGImageDestinationFinalize(destination))
            }
        }
        return parent
    }


    /// 兄弟目录之间切换也必须刷新——用户报的就是"同样 10 个子目录，换过去还是上一批缩略图"。
    /// 同样的条目名、同样的数量，靠像素判断才看得出是不是真的换了。
    func testSwitchingBetweenSiblingFoldersRefreshesEverything() throws {
        let rootParent = root.appendingPathComponent("Root", isDirectory: true)
        for (parentName, color) in [("ParentA", NSColor.red), ("ParentB", NSColor.blue)] {
            let parent = rootParent.appendingPathComponent(parentName, isDirectory: true)
            for folder in ["F1", "F2", "F3"] {
                let album = parent.appendingPathComponent(folder, isDirectory: true)
                try fm.createDirectory(at: album, withIntermediateDirectories: true)
                for number in 0..<4 {
                    let url = album.appendingPathComponent("p\(number).jpg")
                    let context = try XCTUnwrap(CGContext(data: nil, width: 400, height: 400,
                        bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                    context.setFillColor(color.cgColor)
                    context.fill(CGRect(x: 0, y: 0, width: 400, height: 400))
                    let image = try XCTUnwrap(context.makeImage())
                    let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL,
                        "public.jpeg" as CFString, 1, nil))
                    CGImageDestinationAddImage(destination, image, nil)
                    XCTAssertTrue(CGImageDestinationFinalize(destination))
                }
            }
        }

        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        window.setFrame(NSRect(x: 0, y: 0, width: 1200, height: 800), display: false)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        browser.switchMode(.grid)
        let gallery = browser.gridController

        func openAndWait(_ name: String) throws -> [CGImage] {
            browser.open(rootParent.appendingPathComponent(name, isDirectory: true))
            XCTAssertTrue(spin(seconds: 30) { !browser.scanning && browser.session.items.count == 3 },
                          "\(name) 必须先枚举出三个子目录")
            window.contentView?.layoutSubtreeIfNeeded()
            XCTAssertTrue(spin(seconds: 30) {
                (0..<3).allSatisfy { gallery.folderPreviewForTesting(at: $0) != nil }
            }, "\(name) 的三个文件夹都该有拼贴")
            return try (0..<3).map { try XCTUnwrap(gallery.folderPreviewForTesting(at: $0)) }
        }

        let first = try openAndWait("ParentA")
        for (index, collage) in first.enumerated() {
            let color = try XCTUnwrap(averageOfQuadrant(collage, column: 0, row: 0))
            XCTAssertGreaterThan(color.red, color.blue, "A 的拼贴应该是红的（第 \(index) 格）")
        }

        for index in 0..<3 {
            let cell = gallery.collection.item(at: IndexPath(item: index, section: 0)) as? MediaGridItem
        }
        let second = try openAndWait("ParentB")
        for index in 0..<3 {
            let cell = gallery.collection.item(at: IndexPath(item: index, section: 0)) as? MediaGridItem
        }
        for (index, collage) in second.enumerated() {
            let color = try XCTUnwrap(averageOfQuadrant(collage, column: 0, row: 0))
            print("SIBLING index=\(index) rgb=(\(Int(color.red)),\(Int(color.green)),\(Int(color.blue)))")
            XCTAssertGreaterThan(color.blue, color.red,
                                 "换到 ParentB 之后第 \(index) 格还是 ParentA 的拼贴——没有刷新")
        }
    }

    func testSwitchingFolderDropsTheOldCollages() throws {
        let first = try makeParent("First", folderNames: ["A1", "A2", "A3"], color: .red)
        let second = try makeParent("Second", folderNames: ["B1", "B2", "B3"], color: .blue)

        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        window.setFrame(NSRect(x: 0, y: 0, width: 1200, height: 800), display: false)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        browser.switchMode(.grid)

        browser.open(first)
        XCTAssertTrue(spin(seconds: 30) { !browser.scanning && browser.session.items.count == 3 },
                      "第一个目录必须先枚举出三个子目录")
        let gallery = browser.gridController
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(spin(seconds: 30) { (0..<3).allSatisfy { gallery.folderPreviewForTesting(at: $0) != nil } },
                      "第一个目录的三个文件夹都该有拼贴")

        browser.open(second)
        XCTAssertTrue(spin(seconds: 30) { !browser.scanning && browser.session.items.count == 3 },
                      "第二个目录枚举完")
        XCTAssertEqual(browser.session.items.map(\.name), ["B1", "B2", "B3"])
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))

        // 等第二个目录的拼贴到齐，然后**用像素判断**它画的是哪个目录的照片：
        // 第一个目录的照片是红的，第二个是蓝的。只数"有没有拼贴"是不够的——两个目录的照片
        // 数量一样，旧拼贴也能把格子填满，看起来就像没刷新。
        XCTAssertTrue(spin(seconds: 30) { (0..<3).allSatisfy { gallery.folderPreviewForTesting(at: $0) != nil } },
                      "第二个目录的三个文件夹也该拿到拼贴")
        for index in 0..<3 {
            let collage = try XCTUnwrap(gallery.folderPreviewForTesting(at: index))
            let red = try XCTUnwrap(averageOfQuadrant(collage, column: 0, row: 0))
            print("REFRESH index=\(index) red=\(red.red) green=\(red.green) blue=\(red.blue)")
            XCTAssertGreaterThan(red.blue, red.red,
                                 "第 \(index) 格画的是上一个目录（红）的拼贴，而不是当前目录（蓝）的")
        }
    }
}

extension FolderCollageTests {
    func testFolderReopensFromDiskThenMemoryWithoutSourceDecoding() throws {
        let parent = try makeFolderWithSubfolders()
        let album = parent.appendingPathComponent("Trip")
        let cacheRoot = root.appendingPathComponent("IsolatedCache")
        let disk = ThumbnailCache(root: cacheRoot)
        let cold = FolderPreviewProvider(diskCache: disk)
        var first: FolderPreviewProvider.Preview?
        cold.request(folder: album, quadrant: 256) { first = $0 }
        XCTAssertTrue(spin { first != nil })
        XCTAssertEqual(cold.sourceDecodes, 4)
        XCTAssertTrue(disk.flush())
        ThumbnailMemoryStore.shared.removeAll()

        let warm = FolderPreviewProvider(diskCache: ThumbnailCache(root: cacheRoot), decode: { _, _ in
            XCTFail("A fresh provider must read persisted thumbnails, not the originals")
            throw CocoaError(.fileReadUnknown)
        })
        var second: FolderPreviewProvider.Preview?
        warm.request(folder: album, quadrant: 256) { second = $0 }
        XCTAssertTrue(spin { second != nil })
        XCTAssertEqual(warm.diskHits, 4)
        XCTAssertEqual(warm.sourceDecodes, 0)
        XCTAssertEqual(warm.scans, 1, "Even a warm reopen reads the current child list")
        warm.reset()
        var third: FolderPreviewProvider.Preview?
        warm.request(folder: album, quadrant: 256) { third = $0 }
        XCTAssertTrue(spin { third != nil })
        XCTAssertEqual(warm.memoryHits, 4)
        XCTAssertEqual(warm.diskHits, 4, "Returning in the same process avoids another JPEG decode")
        XCTAssertEqual(warm.sourceDecodes, 0)
        XCTAssertEqual(warm.scans, 2)
    }

    func testRepeatedCellRequestsAreCoalescedAndOldDemandIsDiscarded() throws {
        let album = library!
        let gate = DispatchSemaphore(value: 0)
        let entered = expectation(description: "first scan started")
        let provider = FolderPreviewProvider(diskCache: ThumbnailCache(root: root.appendingPathComponent("Cache")),
            scan: { _ in entered.fulfill(); _ = gate.wait(timeout: .now() + 3); return [] })
        var callbacks = 0
        provider.request(folder: album, quadrant: 200, subscriber: "cell") { _ in callbacks += 1 }
        wait(for: [entered], timeout: 2)
        for _ in 0..<100 {
            provider.request(folder: album, quadrant: 200, subscriber: "cell") { _ in callbacks += 1 }
        }
        XCTAssertEqual(provider.pendingCountForTesting, 1)
        provider.setVisibleFolders([])
        gate.signal()
        XCTAssertTrue(spin { provider.scans == 1 })
        XCTAssertEqual(callbacks, 0, "A departed viewport must receive no stale collage")
        XCTAssertEqual(provider.pendingCountForTesting, 0)
    }

    func testLiveFolderSampleStopsAtEightStillImages() throws {
        let children = try FolderPreviewProvider.pictures(in: library)
        XCTAssertEqual(children.count, 8)
        XCTAssertTrue(children.allSatisfy { !$0.isDirectory && ($0.kind == .image || $0.kind == .raw) })
    }
}
