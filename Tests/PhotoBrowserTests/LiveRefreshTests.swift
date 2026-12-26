import XCTest
import AppKit
@testable import PhotoBrowser
@testable import PhotoBrowserCore

/// 外部变化要不要自己出现：内核推事件、应用只重读**当前这一层**，加上挂载/卸载通知照顾侧栏。
///
/// 这些用例钉的是"不轮询、不扫整棵库"的前提：监听只在当前目录上，子目录深处的变化不触发重读；
/// 知道目录变了时必须绕开保鲜期，否则刚拷进来的照片要等窗口过期才出现。
final class LiveRefreshTests: WallTestCase {

    private func makeFolder(_ name: String) throws -> URL {
        let folder = root.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    // MARK: - 目录监听

    func testWatcherCanReleaseItsLastReferenceOnTheStreamQueue() throws {
        let folder = try makeFolder("watcher-release")
        let queue = DispatchQueue(label: "RawGlance.tests.watcher-release")
        let released = expectation(description: "监听器在自己的串行队列上释放，后续任务仍可执行")
        queue.async {
            let watcher = DirectoryWatcher(queue: queue)
            watcher.watch(folder)
            // watch 已经在这条队列排好安装。下面这项持有最后一个强引用，
            // 退出时一定在同一条队列上析构，旧的 queue.sync 在这里会自等并崩溃。
            queue.async { [watcher] in
                XCTAssertEqual(watcher.watched, folder.standardizedFileURL)
                queue.async { [weak watcher] in
                    XCTAssertNil(watcher, "FSEvents 上下文不能强持有监听器")
                    released.fulfill()
                }
            }
        }
        wait(for: [released], timeout: 3)
    }

    func testWatcherReportsChangesToDirectChildren() throws {
        let folder = try makeFolder("watched")
        let watcher = DirectoryWatcher()
        defer { watcher.stop() }
        let reported = expectation(description: "这一层多了一个文件")
        watcher.onChange = { reported.fulfill() }
        watcher.watch(folder)
        XCTAssertEqual(watcher.watched?.path, folder.standardizedFileURL.path, "监听的就是这个目录")

        try writeJPEG(folder.appendingPathComponent("new.jpg"), width: 64, height: 64)
        wait(for: [reported], timeout: 8)
    }

    /// 子目录深处的变化不算：这一层的清单没变，重读只会让整面墙的文件夹拼贴白算一遍。
    func testWatcherIgnoresChangesDeepInsideSubfolders() throws {
        let folder = try makeFolder("watched-deep")
        let deep = folder.appendingPathComponent("sub", isDirectory: true)
        try fm.createDirectory(at: deep, withIntermediateDirectories: true)
        let watcher = DirectoryWatcher()
        defer { watcher.stop() }
        var reports = 0
        watcher.onChange = { reports += 1 }
        watcher.watch(folder)
        // FSEvents 会把监听开始前一瞬的事件也补报回来（上面刚建的 `sub` 就是一条 Created），
        // 先让这些落定再记账，否则量到的是建目录的余波而不是写入。
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        reports = 0

        try writeJPEG(deep.appendingPathComponent("deep.jpg"), width: 64, height: 64)
        RunLoop.current.run(until: Date().addingTimeInterval(3.0))
        XCTAssertEqual(reports, 0, "子目录里的写入不该让当前这一层重读")

        // 同一个监听器对"这一层"的变化仍然要报：证明上面不是因为它根本没工作。
        let reported = expectation(description: "这一层的变化照常报")
        watcher.onChange = { reported.fulfill() }
        try writeJPEG(folder.appendingPathComponent("here.jpg"), width: 64, height: 64)
        wait(for: [reported], timeout: 8)
    }

    func testStoppedWatcherReportsNothing() throws {
        let folder = try makeFolder("watched-stopped")
        let watcher = DirectoryWatcher()
        var reports = 0
        watcher.onChange = { reports += 1 }
        watcher.watch(folder)
        watcher.stop()
        XCTAssertNil(watcher.watched)
        try writeJPEG(folder.appendingPathComponent("ignored.jpg"), width: 64, height: 64)
        RunLoop.current.run(until: Date().addingTimeInterval(2.0))
        XCTAssertEqual(reports, 0)
    }

    // MARK: - 与浏览会话接线

    func testOpeningAFolderWatchesExactlyThatFolder() throws {
        let folder = try makeFolder("session-watch")
        try writeJPEG(folder.appendingPathComponent("a.jpg"), width: 64, height: 64)
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        defer { window.orderOut(nil) }
        browser.switchMode(.grid)
        browser.open(folder)
        XCTAssertTrue(spin(seconds: 15) { !browser.scanning && browser.session.items.count == 1 })
        XCTAssertEqual(browser.watchedDirectoryForTesting?.path, folder.standardizedFileURL.path)
    }

    /// 保鲜期是"零 I/O 直接给缓存"的捷径；FSEvents 报过变化时必须绕开它。
    ///
    /// 两段：先钉缓存那一层的语义（TTL 内给旧清单，`validate: false` 因目录 mtime 变了而不命中），
    /// 再钉用户看得见的结果——不用手动刷新，新文件自己出现在墙上。
    func testAFileAddedWhileBrowsingShowsUpWithoutManualRefresh() throws {
        let folder = try makeFolder("freshness")
        try writeJPEG(folder.appendingPathComponent("first.jpg"), width: 64, height: 64)
        let previous = UserDefaults.standard.object(forKey: DirectoryIndexCache.freshnessKey)
        UserDefaults.standard.set(600, forKey: DirectoryIndexCache.freshnessKey)
        addTeardownBlock {
            if let previous { UserDefaults.standard.set(previous, forKey: DirectoryIndexCache.freshnessKey) }
            else { UserDefaults.standard.removeObject(forKey: DirectoryIndexCache.freshnessKey) }
        }

        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        defer { window.orderOut(nil) }
        browser.switchMode(.grid)
        browser.open(folder)
        XCTAssertTrue(spin(seconds: 15) { !browser.scanning && browser.session.items.count == 1 },
                      "先让这个目录进一次清单缓存")

        try writeJPEG(folder.appendingPathComponent("second.jpg"), width: 64, height: 64)
        XCTAssertEqual(DirectoryIndexCache.shared.listing(for: folder)?.count, 1,
                       "保鲜期内照旧直接给缓存清单：这是保鲜期本来的语义")
        XCTAssertNil(DirectoryIndexCache.shared.listing(for: folder, validate: false),
                     "知道目录变了时不能走缓存：目录 mtime 一动就该重扫")

        XCTAssertTrue(spin(seconds: 15) { browser.session.items.count == 2 },
                      "监听报过变化后应当自己看到新文件（实际 \(browser.session.items.count) 项）")
    }

    // MARK: - 侧栏与工具栏

    func testMountNotificationRebuildsTheSidebarVolumeList() throws {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        defer { window.orderOut(nil) }
        let before = browser.sidebarReloadCountForTesting
        // 真挂一块盘不适合放进自动化用例；这里只钉接线：系统那条通知必须让侧栏重建。
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didMountNotification, object: nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        XCTAssertGreaterThan(browser.sidebarReloadCountForTesting, before, "插盘后侧栏要重建卷列表")
    }

    /// 正在浏览的盘被拔掉：要如实说"目录不可用"，而不是继续摆着上一次的清单（保鲜期那条零 I/O
    /// 捷径正好会摆旧清单），也不能继续盯着一个不存在的目录。
    ///
    /// 真实共享的拔插由探针 `dropout` 模式验收（`umount` 正在浏览的挂载点），这里钉的是处理逻辑。
    func testUnmountNotificationMarksAVanishedDirectoryUnusable() throws {
        let folder = try makeFolder("vanishing")
        try writeJPEG(folder.appendingPathComponent("a.jpg"), width: 64, height: 64)
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        defer { window.orderOut(nil) }
        browser.switchMode(.grid)
        browser.open(folder)
        XCTAssertTrue(spin(seconds: 15) { !browser.scanning && browser.session.items.count == 1 })

        try FileManager.default.removeItem(at: folder)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didUnmountNotification, object: nil,
                                                   userInfo: [NSWorkspace.volumeURLUserInfoKey: root as Any])
        XCTAssertTrue(spin(seconds: 15) { browser.session.loadError != nil },
                      "目录随着盘没了，必须报错而不是继续显示旧清单")
        XCTAssertTrue(browser.session.items.isEmpty)
        XCTAssertNil(browser.watchedDirectoryForTesting, "盘没了就不该继续盯着这个目录")
    }

    func testZoomControlSaysTheSameDirectionItDoes() throws {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        defer { window.orderOut(nil) }
        browser.switchMode(.grid)
        window.layoutIfNeeded()
        let tips = browser.zoomSegmentToolTipsForTesting
        XCTAssertEqual(tips.count, 2, "−/+ 两个分段都要有提示：\(tips)")
        // − 让照片变小、一行更多张（`GridZoom` 顺序是 9/7/5/3），文字不能反过来说。
        XCTAssertFalse(tips[0].contains("少"), "− 的提示不能写成一行更少张：\(tips[0])")
        XCTAssertFalse(tips[1].contains("多"), "+ 的提示不能写成一行更多张：\(tips[1])")
        let before = browser.gridController.zoom.columns
        browser.stepZoomForTesting(-1)
        XCTAssertGreaterThan(browser.gridController.zoom.columns, before, "− 的走向必须是一行更多张")
    }

    func testStreamlinedToolbarAndBottomPathBarAtLaunch() throws {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        defer { window.orderOut(nil) }
        window.layoutIfNeeded()
        let identifiers = Set(window.toolbar?.items.map(\.itemIdentifier) ?? [])
        XCTAssertTrue(identifiers.contains(.navigationBack) && identifiers.contains(.navigationForward),
                      "顶部工具栏应保留返回与前进按钮")
        XCTAssertFalse(identifiers.contains(.navigationUp), "顶部工具栏不再放上一级按钮")
        XCTAssertFalse(identifiers.contains(.folderPath), "路径栏已下移至底栏")
        XCTAssertFalse(identifiers.contains(.zoomLabel), "顶部工具栏已去掉每行张数文字标签")
        XCTAssertTrue(browser.addressBarForTesting.window === window, "启动时底部路径栏已挂载到窗口底栏")
    }
}
