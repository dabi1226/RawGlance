import XCTest
import AppKit
@testable import PhotoBrowser
@testable import PhotoBrowserCore

/// 缩略图的解码顺序：**画面里的先解，余量后补**。
///
/// 现场：2500 张的目录里把视口拉到 50%，看到的第一张图却是从 45% 开始解出来的。原因是请求把
/// "可见范围"和"前后各一圈余量"合成一个连续区间交给管线，而管线严格按数组顺序解码——所以
/// 画面**上方**那圈余量排在了画面上第一张的前面。
///
/// 这些用例钉住：请求顺序必须以可见范围开头，余量跟在后面。排列方式不同（网格、瀑布流），
/// 可见范围本身也不同，但"可见优先"是一样的。
final class ThumbnailOrderTests: WallTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        let key = DirectoryIndexCache.freshnessKey
        let original = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(60, forKey: key)
        addTeardownBlock {
            if let original { UserDefaults.standard.set(original, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
    }

    func testNetworkWallWarmsNeighborsAndFollowsScrollWithoutScanningTheWholeFolder() throws {
        let photos = try makeBigFolder(100)
        let albums = root.appendingPathComponent("Albums", isDirectory: true)
        try fm.createDirectory(at: albums, withIntermediateDirectories: false)
        for n in 0..<100 {
            try fm.createDirectory(at: albums.appendingPathComponent("Roll \(n)"), withIntermediateDirectories: false)
        }
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        window.setContentSize(NSSize(width: 1050, height: 610))
        window.orderBack(nil)
        let grid = browser.gridController
        let cache = DirectoryIndexCache.shared
        defer {
            window.orderOut(nil)
            _ = cache.purgeSubtree(of: root)
        }
        for folder in [albums, photos] {
            let files = try MediaEnumerator.scan(folder, volume: .network)
            cache.store(DirectoryIndexCache.prepareEntry(files, for: folder, volume: .network))
            browser.session.load(folder)
            window.layoutIfNeeded()
            XCTAssertEqual(browser.session.volume, .network)
            func warmed(_ index: Int) -> Bool {
                let item = browser.session.items[index]
                return item.isDirectory
                    ? cache.cachedFolderSample(for: item.url, directoryModified: item.modifiedInterval) != nil
                    : grid.thumbnail(at: index) != nil
            }
            let last = try XCTUnwrap(grid.visibleIndexes.last)
            XCTAssertTrue(spin { warmed(last + 1) }, "相邻一排应预读")
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))
            XCTAssertFalse(warmed(99), "不能从第一屏一直读到末尾")
            grid.scrollToOffsetForTesting(grid.collection.frame.height / 2)
            window.layoutIfNeeded()
            let middle = try XCTUnwrap(grid.visibleIndexes.first)
            XCTAssertGreaterThan(middle, last)
            XCTAssertTrue(spin { warmed(middle) })
            XCTAssertFalse(warmed(99))
        }
    }

    func testDecodeBudgetFollowsTheListingAcrossBothViewsWithoutAccessingANetwork() throws {
        let local = try MediaEnumerator.scan(library)
        let index = DirectoryIndexCache.shared
        let session = BrowserSession()
        let grid = MediaGridViewController(session: session)
        let list = MediaListViewController(session: session)
        _ = grid.view
        _ = list.view
        defer { index.invalidateDirectory(library) }
        for kind in [VolumeKind.network, .local, .network] {
            index.store(DirectoryIndexCache.prepareEntry(local, for: library, volume: kind))
            session.load(library)
            XCTAssertEqual(session.volume, kind)
            grid.updateFiles()
            list.updateFiles()
            let expected = kind == .network ? ThumbnailDecoder.networkReadBudget : ThumbnailDecoder.defaultReadBudget
            XCTAssertEqual(grid.thumbnails.readBudget, expected)
            XCTAssertEqual(list.thumbnails.readBudget, expected)
        }
        let quick = try XCTUnwrap(grid.thumbnails.cancellableQuickDecode)
        let jpeg = try XCTUnwrap(local.first { $0.kind == .image })
        XCTAssertNil(try quick(jpeg.url, 1536, jpeg.version, { true }), "照片墙不使用 JPG 的低清快图")
    }

    /// 造一个够长的目录，好让"拉到中间"有意义。
    private func makeBigFolder(_ count: Int) throws -> URL {
        let big = root.appendingPathComponent("OrderBig", isDirectory: true)
        try fm.createDirectory(at: big, withIntermediateDirectories: true)
        for index in 0..<count {
            try writeJPEG(big.appendingPathComponent(String(format: "p%04d.jpg", index)),
                          width: 400, height: 300)
        }
        return big
    }

    private func grid(_ browser: BrowserController) -> MediaGridViewController {
        browser.gridController
    }

    func testGridAsksForTheVisibleCellsBeforeTheMargin() throws {
        let big = try makeBigFolder(300)
        let browser = BrowserController()
        browser.showWindow(nil)
        defer { browser.window?.orderOut(nil) }
        browser.switchMode(.grid)
        browser.open(big)
        XCTAssertTrue(spin(seconds: 60) { !browser.scanning && browser.session.items.count == 300 },
                      "夹具必须先枚举完")
        browser.window?.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(1))

        // 拉到中间：要让视口真的停在中段。
        let collection = grid(browser).collection
        let limit = max(0, collection.frame.height - collection.visibleRect.height)
        XCTAssertGreaterThan(limit, 100, "三百个条目必须能滚起来")
        grid(browser).scrollToOffsetForTesting(limit / 2)
        browser.window?.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))

        let visible = grid(browser).visibleIndexesForTesting
        XCTAssertFalse(visible.isEmpty, "滚到中间后必须有可见格子")
        XCTAssertGreaterThan(visible.first ?? 0, 0, "前置条件：视口确实停在中段")

        // 滚动引起的是异步重排：等到请求顺序真的以可见首格开头再看，否则读到的是滚动前那份。
        let expected = try XCTUnwrap(visible.first)
        _ = spin(seconds: 5) {
            grid(browser).thumbnails.wantedIndicesForTesting.first == expected
        }
        let wanted = grid(browser).thumbnails.wantedIndicesForTesting
        XCTAssertFalse(wanted.isEmpty, "必须已经排出解码顺序")
        XCTAssertEqual(wanted.first, visible.first,
                       "下一个要解的必须是画面里的第一格（顺序开头=\(wanted.prefix(6))，"
                       + "可见首格=\(visible.first ?? -1)）")

        // 可见范围整体必须排在余量前面：不能出现"顺序里第一个可见格之前还夹着别的格子"。
        let firstVisiblePosition = wanted.firstIndex(of: visible.first ?? -1) ?? -1
        let ahead = wanted.prefix(max(0, firstVisiblePosition)).filter { $0 < (visible.first ?? 0) }
        XCTAssertTrue(ahead.isEmpty,
                      "画面首格之前不该有更靠前的余量格子：\(ahead.prefix(6))")
    }

    func testGridAsksForTheVisibleCellsInReadingOrder() throws {
        let big = try makeBigFolder(300)
        let browser = BrowserController()
        browser.showWindow(nil)
        defer { browser.window?.orderOut(nil) }
        browser.switchMode(.grid)
        browser.open(big)
        XCTAssertTrue(spin(seconds: 60) { !browser.scanning && browser.session.items.count == 300 },
                      "夹具必须先枚举完")
        browser.window?.setContentSize(NSSize(width: 1200, height: 800))
        browser.window?.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))

        let gallery = grid(browser)
        let collection = gallery.collection
        let limit = max(0, collection.frame.height - collection.visibleRect.height)
        XCTAssertGreaterThan(limit, 500, "三百个条目必须能滚起来")
        gallery.scrollToOffsetForTesting(limit / 2)
        browser.window?.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))

        let visible = gallery.visibleIndexesForTesting
        XCTAssertFalse(visible.isEmpty)
        XCTAssertEqual(visible, visible.sorted(), "可见格子必须按阅读顺序排好")
        XCTAssertGreaterThan(visible.first ?? 0, 0, "前置条件：视口确实停在中段")

        let wanted = gallery.thumbnails.wantedIndicesForTesting
        XCTAssertFalse(wanted.isEmpty)
        XCTAssertEqual(Array(wanted.prefix(visible.count)), visible,
                       "可见的格子必须整体排在解码顺序的最前面"
                       + "（顺序开头=\(wanted.prefix(5))，可见=\(visible.prefix(5))）")
    }

}

/// 状态栏那行"当前选中的文件名"必须在每个界面都会变。
///
/// 现场：只有大图模式会更新它——那行字只有 `SinglePhotoViewController.reportStatus()` 在写，
/// 网格、列表、瀑布流里选中图片时它一直停在切模式前的那句话上。
final class SelectionLabelTests: WallTestCase {

    private func makeBrowser(mode: ViewMode) throws -> BrowserController {
        let browser = BrowserController()
        browser.showWindow(nil)
        if mode != .single { browser.switchMode(mode) }
        browser.open(library)
        XCTAssertTrue(spin { !browser.scanning && browser.session.items.count >= 12 },
                      "夹具目录必须先枚举完成")
        XCTAssertTrue(browser.session.selection.isEmpty)
        if mode == .single {
            browser.session.selectFirst()
            browser.openSelection()
        }
        XCTAssertEqual(browser.viewModeForTesting, "\(mode)")
        browser.window?.contentView?.layoutSubtreeIfNeeded()
        return browser
    }

    func testSelectionNameFollowsEveryMode() throws {
        for mode in ViewMode.allCases {
            let browser = try makeBrowser(mode: mode)
            defer { browser.window?.orderOut(nil) }

            let photo = try XCTUnwrap(browser.session.items.indices.first {
                browser.session.item(at: $0)?.isDisplayable == true
            }, "夹具里必须有可显示的照片")

            browser.session.select(index: photo)
            XCTAssertTrue(spin(seconds: 3) {
                browser.selectionLabelText.contains(browser.session.items[photo].name)
            }, "\(mode) 里选中第一张照片后，状态栏必须显示它的名字"
               + "（当前「\(browser.selectionLabelText)」）")

            // 换一张，名字必须跟着换——这才是"对不上"的那半。
            let other = try XCTUnwrap(browser.session.items.indices.first {
                $0 != photo && browser.session.item(at: $0)?.isDisplayable == true
            }, "夹具里必须有第二张照片")
            browser.session.select(index: other)
            XCTAssertTrue(spin(seconds: 3) {
                browser.selectionLabelText.contains(browser.session.items[other].name)
            }, "\(mode) 里换一张后，名字必须跟着换"
               + "（当前「\(browser.selectionLabelText)」，期望含 \(browser.session.items[other].name)）")
        }
    }
}
