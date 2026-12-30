import XCTest
import AppKit
import ImageIO
import UniformTypeIdentifiers
@testable import PhotoBrowser
@testable import PhotoBrowserCore

/// The two folder views, their shared detail view and the listing rules behind them.
///
/// Ported from the legacy `Tests/ui.swift` suite; the assertions and their messages are the ones
/// that suite made.
class NavigationTestCase: WallTestCase {

    /// Sends a key to the canvas, the way the single-photo view receives them.
    func press(_ code: UInt16, on browser: BrowserController, repeatEvent: Bool = false) {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: browser.window!.windowNumber, context: nil,
            characters: "", charactersIgnoringModifiers: "",
            isARepeat: repeatEvent, keyCode: code)!
        browser.canvas.keyDown(with: event)
    }

    /// Explicitly select the first displayable item, then open its detail.
    func makeSingle(showing folder: URL? = nil) throws -> BrowserController {
        let browser = BrowserController()
        browser.showWindow(nil)
        browser.window?.contentView?.layoutSubtreeIfNeeded()
        browser.open(folder ?? library)
        XCTAssertTrue(spin { !browser.scanning && !browser.session.items.isEmpty }, "窗口必须先枚举目录")
        XCTAssertTrue(browser.session.selection.isEmpty)
        browser.session.selectFirst()
        browser.openSelection()
        XCTAssertTrue(browser.singleControllerIsVisible)
        return browser
    }
}

final class AddressBarTests: WallTestCase {
    @MainActor
    func testEachBreadcrumbMenuUsesItsOwnDirectoryWithoutEditingOrChangingSelection() throws {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        let board = NSPasteboard.withUniqueName()
        browser.pathPasteboard = board
        let branch = library.appendingPathComponent("旅拍 $A & '2024'", isDirectory: true)
        let leaf = branch.appendingPathComponent("最终", isDirectory: true)
        try fm.createDirectory(at: leaf, withIntermediateDirectories: true)
        try Data("note".utf8).write(to: leaf.appendingPathComponent("notes.txt"))
        defer { board.releaseGlobally(); FileInfoWindowController.shared.closeForTesting(); window.orderOut(nil) }
        window.setContentSize(NSSize(width: 1550, height: 796))
        browser.showWindow(nil)
        browser.open(leaf)
        XCTAssertTrue(spin { !browser.scanning && browser.session.items.count == 1 })
        browser.session.select(index: 0)
        let selected = browser.session.currentURL
        window.layoutIfNeeded()
        let address = browser.addressBarForTesting
        let cell = try XCTUnwrap(address.cell as? NSPathCell)
        func menu(_ component: String?) throws -> NSMenu {
            let x: CGFloat
            if let component {
                let piece = try XCTUnwrap(cell.pathComponentCells.first { $0.title == component })
                x = cell.rect(of: piece, withFrame: address.bounds, in: address).midX
            } else { x = address.bounds.maxX - 2 }
            let point = address.convert(NSPoint(x: x, y: address.bounds.midY), to: nil)
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: point,
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1))
            return try XCTUnwrap(address.menu(for: event))
        }
        let parentMenu = try menu(branch.lastPathComponent)
        let currentMenu = try menu(leaf.lastPathComponent)
        XCTAssertNil(browser.activeTextEditor)
        XCTAssertFalse(parentMenu.allowsContextMenuPlugIns)
        func run(_ menu: NSMenu, _ title: String) throws {
            let index = try XCTUnwrap(menu.items.firstIndex { $0.title == title })
            menu.performActionForItem(at: index)
        }
        try run(currentMenu, L("将“%@”拷贝为路径名称", leaf.lastPathComponent))
        XCTAssertEqual(board.string(forType: .string), leaf.path)
        try run(parentMenu, L("将“%@”拷贝为路径名称", branch.lastPathComponent))
        XCTAssertEqual(board.string(forType: .string), branch.path)
        var terminalTarget: URL?
        browser.openTerminalDirectory = { url, app, done in
            terminalTarget = url
            XCTAssertEqual(Bundle(url: app)?.bundleIdentifier, "com.apple.Terminal")
            done(nil)
        }
        try run(parentMenu, L("在终端中打开"))
        XCTAssertTrue(spin { terminalTarget != nil })
        XCTAssertEqual(terminalTarget?.path, branch.path)
        try run(parentMenu, L("显示简介"))
        XCTAssertEqual(FileInfoWindowController.shared.windowTitleForTesting, L("%@ 简介", branch.lastPathComponent))
        FileInfoWindowController.shared.closeForTesting()
        XCTAssertEqual(browser.session.currentURL, selected)
        XCTAssertEqual(browser.session.directory?.path, leaf.path)
        try run(parentMenu, L("在上层文件夹中显示"))
        XCTAssertTrue(spin { browser.session.directory?.path == self.library.path && browser.session.currentURL?.path == branch.path })
        try run(currentMenu, L("将“%@”拷贝为路径名称", leaf.lastPathComponent))
        XCTAssertEqual(board.string(forType: .string), branch.path, "过期菜单不能复制另一个目录的路径")
        browser.goBack()
        XCTAssertEqual(browser.session.directory?.path, leaf.path)
        // A long temp path may take the entire width. Verify the blank area with a short path.
        address.showDirectory(URL(fileURLWithPath: "/", isDirectory: true))
        window.layoutIfNeeded()
        let last = try XCTUnwrap(cell.pathComponentCells.last)
        XCTAssertLessThan(cell.rect(of: last, withFrame: address.bounds, in: address).maxX, address.bounds.maxX - 2)
        XCTAssertNotNil(try menu(nil).item(withTitle: L("编辑路径")))
        XCTAssertNil(try menu("/").item(withTitle: L("在上层文件夹中显示")))
    }

    @MainActor
    func testTextFieldAndSearchMenusTargetNativeEditorOnly() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 180),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        let expected = ["撤销", "重做", "剪切", "拷贝", "粘贴", "全选"]
        for field in [BrowserTextField(frame: NSRect(x: 10, y: 30, width: 320, height: 24)),
                      BrowserSearchField(frame: NSRect(x: 10, y: 70, width: 320, height: 26))] {
            window.contentView?.addSubview(field)
            field.stringValue = "旅行 2025"
            field.selectText(nil)
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            let point = field.convert(NSPoint(x: 40, y: 12), to: nil)
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: point,
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 2, clickCount: 1, pressure: 1))
            let menu = try XCTUnwrap(editor.menu(for: event))
            XCTAssertEqual(menu.items.filter { !$0.isSeparatorItem }.map(\.title), expected)
            XCTAssertFalse(menu.allowsContextMenuPlugIns)
            for title in ["剪切", "拷贝", "粘贴", "全选"] {
                XCTAssertTrue(menu.item(withTitle: title)?.target === editor)
            }
            editor.insertText("作品", replacementRange: editor.selectedRange())
            editor.breakUndoCoalescing()
            let undo = try XCTUnwrap(editor.menu(for: event))
            let undoIndex = try XCTUnwrap(undo.items.firstIndex { $0.title == "撤销" })
            XCTAssertTrue(undo.items[undoIndex].isEnabled)
            undo.performActionForItem(at: undoIndex)
            XCTAssertEqual(editor.string, "旅行 2025")
            let redo = try XCTUnwrap(editor.menu(for: event))
            redo.performActionForItem(at: try XCTUnwrap(redo.items.firstIndex { $0.title == "重做" }))
            XCTAssertEqual(editor.string, "作品")
            let select = try XCTUnwrap(editor.menu(for: event))
            select.performActionForItem(at: try XCTUnwrap(select.items.firstIndex { $0.title == "全选" }))
            XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: 2))
            window.makeFirstResponder(nil)
        }
    }

    func testSlowPathResolutionCannotDelayOrReplaceANewerDestination() throws {
        let session = BrowserSession()
        let slow = try XCTUnwrap(library)
        let target = try XCTUnwrap(root)
        let entered = expectation(description: "第一条路径开始解析")
        let returned = expectation(description: "已取消的路径结束解析")
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        session.loadAddress(resolve: {
            XCTAssertFalse(Thread.isMainThread)
            entered.fulfill()
            if gate.wait(timeout: .now() + 5) != .success { XCTFail("不应等第一条慢路径才能继续导航") }
            returned.fulfill()
            return slow
        }) { _ in XCTFail("旧路径不应再提交") }
        wait(for: [entered], timeout: 2)
        session.loadAddress(target) { result in
            if case .failure(let error) = result { XCTFail(String(describing: error)) }
        }
        XCTAssertTrue(spin(seconds: 3) { session.directory?.path == target.path })
        gate.signal()
        wait(for: [returned], timeout: 2)
        XCTAssertEqual(session.directory?.path, target.path)
    }

    func testRelativeAddressAndInvalidInputKeepTheResolvedHistory() throws {
        let browser = BrowserController()
        browser.open(library)
        XCTAssertTrue(spin { !browser.scanning })
        browser.submitAddress("..")
        XCTAssertTrue(spin { browser.session.directory?.path == root.standardizedFileURL.path })
        browser.submitAddress("file://example.invalid/share")
        XCTAssertTrue(spin { browser.statusTextForTesting.contains("请输入文件夹路径") })
        XCTAssertEqual(browser.session.directory?.path, root.standardizedFileURL.path)
        browser.goBack()
        XCTAssertEqual(browser.session.directory?.path, library.path)
    }

    func testWindowKeepsPlainTitleDuringLoadingAndAfterReturningFromDetail() throws {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        browser.open(library)
        XCTAssertEqual(window.title, library.lastPathComponent)
        XCTAssertNil(window.representedURL)
        XCTAssertTrue(spin { !browser.session.isLoading })
        XCTAssertNil(browser.session.loadError)
        XCTAssertNil(window.representedURL, "本地目录扫描完成后也不应启用代理图标")
        let photo = try XCTUnwrap(browser.session.items.first(where: { $0.isPhoto }))
        browser.session.select(photo.url)
        browser.openSelection()
        XCTAssertTrue(browser.singleControllerIsVisible)
        XCTAssertNil(window.representedURL)
        browser.switchMode(.list)
        window.layoutIfNeeded()
        XCTAssertEqual(window.title, library.lastPathComponent)
        XCTAssertEqual(window.titleVisibility, .visible)
        XCTAssertNil(window.representedURL)
        browser.open(root.appendingPathComponent("不存在", isDirectory: true))
        XCTAssertTrue(spin { !browser.session.isLoading && browser.session.loadError != nil })
        XCTAssertNil(window.representedURL)
    }

    func testCachedDirectoryHasNoProxyIconOnAnyVolume() throws {
        let cache = DirectoryIndexCache.shared
        let key = DirectoryIndexCache.freshnessKey
        let saved = BrowserStorage.defaults.object(forKey: key)
        BrowserStorage.defaults.set(60, forKey: key)
        defer {
            BrowserStorage.defaults.set(saved, forKey: key)
            cache.invalidateDirectory(library)
        }
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        let files = try MediaEnumerator.scan(library)
        for volume in [VolumeKind.local, .removable, .network, .unknown] {
            cache.store(DirectoryIndexCache.prepareEntry(files, for: library, volume: volume))
            browser.session.load(library)
            XCTAssertEqual(browser.session.volume, volume)
            for mode in [ViewMode.list, .grid] {
                browser.switchMode(mode)
                window.layoutIfNeeded()
                XCTAssertEqual(window.title, library.lastPathComponent)
                XCTAssertNil(window.representedURL, "\(volume) / \(mode)")
            }
        }
    }

    func testTypedAddressKeepsCurrentFolderOnFailureAndRecordsSuccessfulNavigation() throws {
        let destination = root.appendingPathComponent("相册 11", isDirectory: true)
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        browser.showWindow(nil)
        window.setContentSize(BrowserController.openingSize)
        defer { window.orderOut(nil) }
        browser.open(library)
        XCTAssertTrue(spin { !browser.scanning && !browser.session.items.isEmpty })
        browser.session.selectFirst()
        window.layoutIfNeeded()
        let selected = try XCTUnwrap(browser.session.currentURL)
        let toolbar = try XCTUnwrap(window.toolbar)
        XCTAssertFalse(toolbar.items.contains { $0.itemIdentifier == .folderPath },
                       "路径栏已移至底部状态栏，顶部工具栏不应再放路径栏")
        XCTAssertFalse(toolbar.items.contains { $0.itemIdentifier == .navigationUp },
                       "顶部工具栏只保留返回/前进，不再放上一级按钮")
        let address = browser.addressBarForTesting
        XCTAssertTrue(address.window === window, "底部路径栏必须装进实际窗口")
        XCTAssertNil(address.toolTip, "路径栏悬停时不显示操作教程")
        XCTAssertTrue(address.isDescendant(of: try XCTUnwrap(window.contentView)),
                      "底部路径栏必须位于窗口内容区的底栏内")

        let cell = try XCTUnwrap(address.cell as? NSPathCell)
        let current = try XCTUnwrap(cell.pathComponentCells.last)
        let frame = cell.rect(of: current, withFrame: address.bounds, in: address)
        let point = address.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil)
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point,
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1))
        address.mouseDown(with: click)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertEqual(editor.string, library.path)
        XCTAssertEqual(editor.selectedRange().length, (library.path as NSString).length)

        func enter(_ value: String) {
            editor.string = value
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        }
        enter(root.appendingPathComponent("不存在的目录").path)
        XCTAssertTrue(spin { browser.statusTextForTesting.contains("找不到这个文件夹") })
        XCTAssertEqual(browser.session.directory?.path, library.path)
        XCTAssertEqual(browser.session.currentURL, selected)
        XCTAssertTrue(window.firstResponder === editor, "出错后应直接在地址栏修正")

        enter(library.appendingPathComponent("Photo1.jpg").path)
        XCTAssertTrue(spin { browser.statusTextForTesting.contains("不是文件夹") })
        XCTAssertEqual(browser.session.directory?.path, library.path)
        XCTAssertEqual(browser.session.currentURL, selected)

        enter(destination.absoluteString)
        XCTAssertTrue(spin { browser.session.directory?.path == destination.path })
        XCTAssertTrue(browser.session.items.isEmpty, "空目录也可以成功跳转")
        browser.goBack()
        XCTAssertEqual(browser.session.directory?.path, library.path)
        browser.goForward()
        XCTAssertEqual(browser.session.directory?.path, destination.path)
    }

    func testBreadcrumbsNeverAttachFileURLsAndNavigateToParentOnClick() throws {
        let nested = library.appendingPathComponent("子相册", isDirectory: true)
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        browser.showWindow(nil)
        window.setContentSize(BrowserController.openingSize)
        defer { window.orderOut(nil) }
        browser.open(nested)
        XCTAssertTrue(spin { !browser.scanning && browser.session.directory?.path == nested.path })
        window.layoutIfNeeded()

        let address = browser.addressBarForTesting
        XCTAssertNil(address.url, "地址栏不得直接绑定 NSPathControl.url，避免主线程同步探测 SMB 祖先图标")
        XCTAssertFalse(address.pathItems.isEmpty)
        XCTAssertTrue(address.pathItems.allSatisfy { $0.url == nil && $0.image == nil },
                      "面包屑节点只保留纯文本标题，不得携带触发主线程 I/O 的 URL 或图标")

        let cell = try XCTUnwrap(address.cell as? NSPathCell)
        XCTAssertGreaterThanOrEqual(cell.pathComponentCells.count, 2)
        let parentCell = cell.pathComponentCells[cell.pathComponentCells.count - 2]
        XCTAssertEqual(parentCell.title, library.lastPathComponent)
        let parentRect = cell.rect(of: parentCell, withFrame: address.bounds, in: address)
        let clickPoint = address.convert(NSPoint(x: parentRect.midX, y: parentRect.midY), to: nil)
        if let down = NSEvent.mouseEvent(with: .leftMouseDown, location: clickPoint, modifierFlags: [],
                                         timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                         eventNumber: 10, clickCount: 1, pressure: 1),
           let up = NSEvent.mouseEvent(with: .leftMouseUp, location: clickPoint, modifierFlags: [],
                                       timestamp: 0.02, windowNumber: window.windowNumber, context: nil,
                                       eventNumber: 11, clickCount: 1, pressure: 0) {
            window.postEvent(up, atStart: true)
            address.mouseDown(with: down)
        }
        XCTAssertTrue(spin { !browser.scanning && browser.session.directory?.path == library.path },
                      "点击父级面包屑应当跳转到对应上级目录")
    }
}

/// Window and single-photo view behaviour.
final class WindowAndSingleViewTests: NavigationTestCase {

    func testReselectingInUnchangedDirectoryRestoresPhotoAndFollowsResort() throws {
        let browser = try makeSingle()
        defer { browser.window?.orderOut(nil) }
        let session = browser.session
        XCTAssertTrue(spin { !session.isLoading && browser.displayedIndex != nil })
        let original = try XCTUnwrap(session.currentURL)
        let revision = session.listingRevision
        session.setSelection([])
        XCTAssertNil(session.current)
        session.select(original)
        if !browser.singleControllerIsVisible { browser.openSelection() }
        XCTAssertEqual(session.listingRevision, revision)
        XCTAssertTrue(spin { browser.displayedIndex == session.selection.first && browser.canvas.displayedURL == original })
        session.ascending.toggle()
        XCTAssertEqual(session.currentURL, original)
        XCTAssertTrue(spin { browser.displayedIndex == session.selection.first && browser.canvas.displayedURL == original })
    }

    func testWindowEnumeratesAndDisplaysTheFirstPhoto() throws {
        let browser = try makeSingle()
        defer { browser.window?.orderOut(nil) }

        XCTAssertTrue(spin { browser.displayedIndex != nil }, "窗口应当枚举并显示一张图片")
        XCTAssertEqual(browser.session.current?.name, "Photo1.jpg",
                       "主动选取首张可显示的照片时应跳过目录和非媒体文件")
        XCTAssertTrue(spin { browser.canvas.displayedImage != nil },
                      "画布必须持有选中项的解码像素")
        XCTAssertGreaterThanOrEqual(browser.files.count, 12,
                                    "会话必须列出目录里的每个条目（\(browser.files.count)）")
    }

    func testArrowKeysStepOverNonDisplayableEntries() throws {
        let browser = try makeSingle()
        defer { browser.window?.orderOut(nil) }
        XCTAssertTrue(spin { browser.displayedIndex != nil })

        let firstPhotoIndex = browser.index
        press(123, on: browser)          // left
        XCTAssertEqual(browser.index, firstPhotoIndex,
                       "在第一张照片处按左键，应当越过目录和非媒体文件后停住")
        press(124, on: browser)          // right
        XCTAssertTrue(spin { browser.displayedIndex == browser.index },
                      "真实的 AppKit keyDown 应当显示下一张图片")
        press(123, on: browser)
        XCTAssertTrue(spin { browser.displayedIndex == firstPhotoIndex },
                      "反向应当回到第一张照片")
    }

    /// Rapid repeat events over already-decoded images must swap synchronously and hit the cache
    /// every time — this is the interaction the app is built around.
    func testRapidRepeatEventsSwapWarmImagesSynchronously() throws {
        let browser = try makeSingle()
        defer { browser.window?.orderOut(nil) }
        XCTAssertTrue(spin { browser.displayedIndex != nil })
        let firstPhotoIndex = browser.index
        // The listing leads with the folder and the non-media file, so the first photo is not index 0.
        XCTAssertEqual(browser.session.current?.name, "Photo1.jpg",
                       "第一张可显示的照片应当是 Photo1.jpg")

        // Warm both directions and come back to the first photo: the loop below starts from the
        // first photo and must return to it, which is what makes "synchronous" meaningful.
        press(124, on: browser)
        XCTAssertTrue(spin { browser.displayedIndex == browser.index },
                      "第一次右键应当显示下一张照片")
        press(123, on: browser)
        XCTAssertTrue(spin { browser.displayedIndex == firstPhotoIndex },
                      "左键应当回到第一张照片")

        let secondPhotoIndex = try XCTUnwrap(
            browser.session.items.indices.first { $0 > firstPhotoIndex
                && browser.session.items[$0].isDisplayable },
            "第一张照片之后必须还有一张可显示的照片")
        // A thumbnail can satisfy displayedIndex before the full preview is decoded.
        // Verify both entries at the active size before counting warm cache hits.
        XCTAssertTrue(spin {
            browser.pipeline.cachedPreview(index: firstPhotoIndex) != nil &&
                browser.pipeline.cachedPreview(index: secondPhotoIndex) != nil
        }, "两张照片在当前窗口尺寸下都应当完成大图预热")
        let hitsBefore = browser.pipeline.cacheHits
        var allSynchronous = true
        for _ in 0..<100 {
            press(124, on: browser, repeatEvent: true)
            allSynchronous = allSynchronous && browser.displayedIndex == secondPhotoIndex
            press(123, on: browser, repeatEvent: true)
            allSynchronous = allSynchronous && browser.displayedIndex == firstPhotoIndex
        }
        XCTAssertTrue(allSynchronous, "所有快速重复事件都应当同步换图（热图）")
        XCTAssertEqual(browser.pipeline.cacheHits - hitsBefore, 200,
                       "200 次热键翻页应当全部命中缓存")
    }

    func testEndKeySelectsTheLastDisplayablePhotoAndStaysInBounds() throws {
        let browser = try makeSingle()
        defer { browser.window?.orderOut(nil) }
        XCTAssertTrue(spin { browser.displayedIndex != nil })

        let lastDisplayable = try XCTUnwrap(browser.session.items.lastIndex { $0.isDisplayable })
        press(119, on: browser)          // end
        XCTAssertEqual(browser.index, lastDisplayable,
                       "End 键应当选中最后一张可显示的照片，越过目录和非媒体文件")
        press(124, on: browser, repeatEvent: true)
        XCTAssertEqual(browser.index, lastDisplayable,
                       "在最后一张照片处重复按右键应当保持在界内")
        XCTAssertTrue(spin { browser.displayedIndex == browser.index },
                      "待解码完成后应当显示最终图片")
    }

    func testResizePreservesTheVisibleImage() throws {
        let browser = try makeSingle()
        defer { browser.window?.orderOut(nil) }
        XCTAssertTrue(spin { browser.canvas.displayedImage != nil })

        browser.window?.setContentSize(NSSize(width: 800, height: 600))
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        XCTAssertNotNil(browser.canvas.displayedImage,
                        "改变窗口大小应当在重建预览时保留可见图片")
    }

    func testPreviewWarmsBothDirectionsAcrossMultipleSidecarsAndRefilters() throws {
        let folder = root.appendingPathComponent("Burst", isDirectory: true)
        try fm.createDirectory(at: folder.appendingPathComponent("Folder.jpg", isDirectory: true),
                               withIntermediateDirectories: true)
        for i in 1...6 {
            try writeJPEG(folder.appendingPathComponent("\(i)-a.jpg"), width: 500, height: 300, number: i)
            for ext in ["xmp", "aae", "txt"] {
                try Data().write(to: folder.appendingPathComponent("\(i)-b.\(ext)"))
            }
        }
        let browser = try makeSingle(showing: folder)
        defer { browser.window?.orderOut(nil) }
        let session = browser.session
        let rows = Array(session.displayableIndices)
        XCTAssertEqual(rows, [1, 5, 9, 13, 17, 21])
        session.select(index: rows[2])
        XCTAssertTrue(spin(seconds: 3) {
            [5, 9, 13, 17].allSatisfy { browser.pipeline.cachedPreview(index: $0) != nil }
        })
        XCTAssertNil(browser.pipeline.cachedPreview(index: 0))
        XCTAssertNil(browser.pipeline.cachedPreview(index: 21))
        let hits = browser.pipeline.cacheHits
        press(124, on: browser)
        XCTAssertEqual(browser.canvas.displayedURL, session.currentURL)
        XCTAssertGreaterThan(browser.pipeline.cacheHits, hits)
        session.selectedExtensions = ["jpg"]
        XCTAssertEqual(session.displayableIndices, IndexSet(integersIn: 1...6))
        XCTAssertEqual(session.current?.name, "4-a.jpg")
        session.step(0)
        XCTAssertEqual(session.current?.name, "4-a.jpg")
        session.step(-1)
        XCTAssertEqual(session.current?.name, "3-a.jpg")
    }

    func testArrowKeysNavigateAcrossRawPhotosAndSkipSidecars() throws {
        let rawFolder = root.appendingPathComponent("RawShoot", isDirectory: true)
        try fm.createDirectory(at: rawFolder, withIntermediateDirectories: true)
        try fm.createDirectory(at: rawFolder.appendingPathComponent("00-Subfolder"),
                               withIntermediateDirectories: true)

        let dngURL = rawFolder.appendingPathComponent("01-shot.DNG")
        let context = try XCTUnwrap(CGContext(data: nil, width: 640, height: 480,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(NSColor.systemTeal.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 640, height: 480))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
            dngURL as CFURL, UTType.tiff.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))

        try Data("<x:xmpmeta/>".utf8).write(to: rawFolder.appendingPathComponent("02-shot.xmp"))
        try writeJPEG(rawFolder.appendingPathComponent("03-shot.jpg"), width: 640, height: 480)

        let browser = try makeSingle(showing: rawFolder)
        defer { browser.window?.orderOut(nil) }

        XCTAssertTrue(spin { browser.displayedIndex != nil && browser.canvas.displayedImage != nil },
                      "选中第一张 RAW 照片后应在大图中解码显示")
        XCTAssertEqual(browser.session.current?.name, "01-shot.DNG")
        XCTAssertEqual(browser.session.current?.kind, .raw)

        press(124, on: browser) // right: step over .xmp sidecar to .jpg
        XCTAssertEqual(browser.session.current?.name, "03-shot.jpg",
                       "右键翻页应当越过 .xmp 附属文件并落到下一张照片")
        XCTAssertTrue(spin { browser.canvas.displayedURL?.lastPathComponent == "03-shot.jpg" })

        press(123, on: browser) // left: step back over .xmp sidecar to .DNG
        XCTAssertEqual(browser.session.current?.name, "01-shot.DNG",
                       "左键翻页应当回到上一张 RAW 照片，而不是跳过 RAW")
        XCTAssertTrue(spin { browser.canvas.displayedURL?.lastPathComponent == "01-shot.DNG" })
    }

    func testSpacebarAndHoverOverlaysDriveInstantPreviewAndEscReturns() throws {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        browser.showWindow(nil)
        window.setFrame(NSRect(x: 0, y: 0, width: 1280, height: 820), display: false)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }

        browser.switchMode(.grid)
        browser.open(library)
        XCTAssertTrue(spin { !browser.scanning && browser.session.items.count >= 12 })
        window.layoutIfNeeded()

        let firstPhotoIndex = try XCTUnwrap(browser.session.items.firstIndex { $0.isDisplayable })
        XCTAssertTrue(spin(seconds: 10) { browser.gridController.thumbnails.preview(at: firstPhotoIndex) != nil },
                      "网格应先解好选中图的 1536px 缓存")
        browser.session.select(index: firstPhotoIndex)

        // 在网格里按空格：0ms 立即用已解码缩略图垫底进入内建大图预览。
        if let spaceDown = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                            timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                            characters: " ", charactersIgnoringModifiers: " ",
                                            isARepeat: false, keyCode: 49) {
            NSApp.sendEvent(spaceDown)
        }
        XCTAssertTrue(browser.singleControllerIsVisible, "网格里按空格应立即进入内建大图")
        XCTAssertNotNil(browser.canvas.displayedImage, "进入预览首帧即应有 0ms 缓存图像垫底，不能黑屏白等")

        // 验证第一张照片时左侧上一张隐藏、右侧下一张可用，悬停右缘浮现并支持纯鼠标点击翻页。
        let single = browser.singleControllerForTesting
        window.layoutIfNeeded()
        XCTAssertFalse(single.canStepPreviousForTesting, "首张可显示照片不应显示上一张热区")
        XCTAssertTrue(single.canStepNextForTesting, "有后续照片时必须开启右侧下一张热区")
        single.simulateHoverInCanvasForTesting(at: NSPoint(x: browser.canvas.bounds.width - 24,
                                                           y: browser.canvas.bounds.midY))
        XCTAssertEqual(single.nextOverlayAlphaForTesting, 1.0, accuracy: 0.01)

        let firstName = browser.session.current?.name
        single.clickNextOverlayForTesting()
        XCTAssertNotEqual(browser.session.current?.name, firstName, "点击右侧悬浮按钮必须翻到下一张")
        XCTAssertTrue(single.canStepPreviousForTesting, "翻到第二张后左侧上一张热区立即启用")
        single.clickPreviousOverlayForTesting()
        XCTAssertEqual(browser.session.current?.name, firstName, "点击左侧悬浮按钮必须翻回上一张")

        // 详情只有一级，即使放大后也能直接返回原视图。
        XCTAssertTrue(spin { browser.canvas.displayedImage != nil })
        browser.canvas.setZoom(2.0)
        XCTAssertEqual(browser.canvas.zoom, 2.0, accuracy: 0.01)
        press(53, on: browser)
        XCTAssertTrue(browser.gridControllerIsVisible, "放大状态下按一次 Esc 就应返回缩略图墙")

        // 再次进入后按空格也能一键退回缩略图墙。
        browser.openSelection()
        XCTAssertTrue(browser.singleControllerIsVisible)
        XCTAssertEqual(browser.canvas.zoom, 1.0, accuracy: 0.01, "重新打开应适应窗口")
        press(49, on: browser) // Space -> exit back to grid on still photo
        XCTAssertTrue(browser.gridControllerIsVisible, "静态照片预览下按空格应秒退回之前的浏览视图")
    }
}

/// Either folder layout can open the same detail view.
final class ViewModeTests: NavigationTestCase {

    func testEachModeInstallsItsOwnView() throws {
        let browser = try makeSingle()
        defer { browser.window?.orderOut(nil) }

        XCTAssertTrue(browser.session.items.contains { $0.isDirectory },
                      "目录应当与照片一起列出，目录树才走得下去")

        browser.switchMode(.grid)
        browser.window?.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(browser.gridControllerIsVisible, "网格模式应当装上缩略图墙")
        XCTAssertTrue(spin { browser.gridController.thumbnails.decodedCount > 0 },
                      "网格应当为可见格子解码缩略图")

        browser.switchMode(.list)
        browser.window?.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(browser.listControllerIsVisible, "列表模式应当装上表格")
        XCTAssertEqual(browser.listController.numberOfRowsForTesting, browser.session.items.count,
                       "列表应当显示每个条目，含目录")

        browser.switchMode(.single)
        XCTAssertTrue(spin { browser.displayedIndex != nil },
                      "切回大图模式应当继续显示一张图片")
    }
}

/// Filtering, sorting and search.
final class ListingRulesTests: NavigationTestCase {
    func testLargeFolderUsesLatestOrderQueryAndLiveSelectionAcrossNavigation() throws {
        let dir = root.appendingPathComponent("large", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for n in 0..<3200 {
            let suffix = n.isMultiple(of: 2) ? "jpg" : "dng"
            try Data([0]).write(to: dir.appendingPathComponent("Photo\(n).\(suffix)", isDirectory: false))
        }
        let session = BrowserSession()
        session.load(dir)
        session.setSort(key: .name, ascending: false)
        session.searchText = "Photo31"
        session.selectedExtensions = ["jpg"]
        XCTAssertTrue(spin { !session.isLoading && !session.isArranging })
        XCTAssertEqual(session.items.count, 55)
        XCTAssertEqual(session.items.first?.name, "Photo3198.jpg")
        XCTAssertEqual(session.totalUnfilteredCount, 3200)
        session.searchText = ""
        session.selectedExtensions = []
        XCTAssertTrue(spin { !session.isArranging && session.items.count == 3200 })
        session.select(index: 1)
        session.setSort(key: .size, ascending: true)
        session.setSort(key: .name, ascending: true)
        session.searchText = "Photo0"
        session.searchText = "photo3"
        session.select(index: 11)
        let selected = try XCTUnwrap(session.current)
        XCTAssertTrue(session.isArranging)
        XCTAssertEqual(selected.name, "Photo3188.jpg")
        XCTAssertTrue(spin { !session.isArranging })
        XCTAssertEqual(session.current, selected)
        XCTAssertEqual(session.items.first?.name, "Photo3.dng")
        XCTAssertEqual(session.index(of: selected.url), session.selection.first)
        XCTAssertEqual(session.stillIndices, IndexSet(session.items.indices))
        session.searchText = "Photo31"
        session.forget([selected.url])
        XCTAssertTrue(spin { !session.isArranging })
        XCTAssertEqual(session.items.count, 110)
        XCTAssertNil(session.index(of: selected.url))
        session.searchText = ""
        session.setSort(key: .name, ascending: false)
        session.load(library)
        XCTAssertTrue(spin { !session.isLoading && !session.isArranging })
        RunLoop.main.run(until: Date().addingTimeInterval(0.18))
        XCTAssertEqual(session.directory, library)
        XCTAssertEqual(session.items.filter(\.isPhoto).count, 12)
        XCTAssertNil(session.current)
    }

    func testChangingFiltersDuringScanAndAfterSortingPreservesCompleteOrder() throws {
        let session = BrowserSession()
        session.load(library)
        // The scan already captured the initial name order. Change it before
        // the main queue accepts the result, then exercise both filter indexes.
        session.setSort(key: .name, ascending: false)
        session.selectedExtensions = ["jpg"]
        session.searchText = "photo1"
        XCTAssertTrue(spin { !session.isLoading })
        XCTAssertEqual(session.items.map(\.name), ["Photo12.jpg", "Photo11.jpg", "Photo10.jpg", "Photo1.jpg"])
        session.select(index: 1)
        let wanted = session.currentURL
        session.searchText = ""
        session.selectedExtensions = []
        XCTAssertEqual(session.currentURL, wanted)
        for key in SortKey.allCases {
            for ascending in [true, false] {
                session.setSort(key: key, ascending: ascending)
                let ordered = session.items
                session.selectedExtensions = ["jpeg"]
                XCTAssertEqual(session.items, ordered.filter { $0.isDirectory || $0.name.hasSuffix(".JPEG") })
                session.searchText = "Photo"
                XCTAssertEqual(session.items.map(\.name), ["Photo2.JPEG"])
                session.selectedExtensions = []
                XCTAssertEqual(session.items, ordered.filter { $0.name.hasPrefix("Photo") })
                session.searchText = ""
                XCTAssertEqual(session.items, ordered)
            }
        }
    }


    func testFilteringSortingAndSearch() throws {
        let browser = try makeSingle()
        defer { browser.window?.orderOut(nil) }

        browser.session.selectedExtensions = ["mov"]
        XCTAssertTrue(browser.session.items.allSatisfy { $0.isDirectory },
                      "没有 MOV 文件时仍应保留可进入的目录")
        browser.session.selectedExtensions = []

        browser.session.searchText = "Photo1"
        XCTAssertEqual(browser.session.items.count, 4,
                       "搜索应当匹配 Photo1、Photo10、Photo11、Photo12（\(browser.session.items.count)）")
        browser.session.searchText = ""

        browser.session.sortKey = .size
        browser.session.ascending = false
        let sizes = browser.session.items.filter { !$0.isDirectory }.map(\.size)
        XCTAssertEqual(sizes, sizes.sorted(by: >), "按大小排序应当是降序")

        browser.session.sortKey = .name
        browser.session.ascending = true
        let names = browser.session.items.filter { !$0.isDirectory }.map(\.name)
        // Natural ordering means Photo1 < Photo2 < Photo10, not the ASCII order 1, 10, 2.
        let one = names.firstIndex(of: "Photo1.jpg")
        let two = names.firstIndex(of: "Photo2.JPEG")
        let ten = names.firstIndex(of: "Photo10.jpg")
        XCTAssertTrue(one != nil && two != nil && ten != nil && one! < two! && two! < ten!,
                      "按名称排序应当是自然序：Photo1 < Photo2 < Photo10（得到 \(names.prefix(4))）")
        XCTAssertEqual(browser.session.items.first?.isDirectory, true,
                       "目录应当排在列表最前，与访达一致")
    }

    func testExtensionCountsSelectionsAndNavigation() throws {
        let directory = root.appendingPathComponent("混合格式", isDirectory: true)
        let nested = directory.appendingPathComponent("子目录.jpg", isDirectory: true)
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        defer {
            DirectoryIndexCache.shared.invalidateDirectory(directory)
            DirectoryIndexCache.shared.invalidateDirectory(nested)
        }
        for name in ["旅行.JPG", "街拍.jpg", "旅行.JPEG", "旅行.ArW", "清单", "一.xmp", "二.XMP", "三.Xmp"] {
            try Data().write(to: directory.appendingPathComponent(name))
        }
        try Data().write(to: nested.appendingPathComponent("唯一.png"))
        let session = BrowserSession()
        session.load(directory)
        XCTAssertTrue(spin { !session.isLoading })
        XCTAssertEqual(BrowserSession.extensionTitle("jpg"), "JPG")
        XCTAssertEqual(BrowserSession.extensionTitle(""), "无后缀")

        func counts() -> [String: Int] {
            Dictionary(uniqueKeysWithValues: session.availableExtensions.map { ($0.suffix, $0.count) })
        }
        let all = ["jpg": 2, "jpeg": 1, "arw": 1, "xmp": 3, "": 1]
        XCTAssertEqual(counts(), all, "目录名带点也不能算进 JPG 文件数")
        XCTAssertEqual(session.availableExtensions.map { $0.count }, [3, 2, 1, 1, 1])
        XCTAssertEqual(session.availableExtensions.compactMap { $0.suffix.isEmpty ? nil : $0.suffix },
                       ["xmp", "jpg", "arw", "jpeg"])

        session.select(nested)
        session.selectedExtensions = ["JPG", "jpg", "arw"]
        XCTAssertFalse(session.selectedItems.contains(where: \.isDirectory))
        session.selectAll()
        XCTAssertEqual(session.selectedItems.count, 3, "按后缀全选时不应包括子目录")
        XCTAssertEqual(session.selectedExtensions, ["jpg", "arw"])
        XCTAssertEqual(Set(session.items.map(\.name)), ["子目录.jpg", "旅行.JPG", "街拍.jpg", "旅行.ArW"])
        session.searchText = "旅行"
        XCTAssertEqual(Set(session.items.map(\.name)), ["旅行.JPG", "旅行.ArW"])
        session.toggleSort(.size)
        XCTAssertEqual(counts(), all, "搜索和筛选不能缩小可选后缀的范围")
        session.searchText = ""
        session.selectedExtensions = [""]
        XCTAssertEqual(Set(session.items.map(\.name)), ["子目录.jpg", "清单"])
        session.selectedExtensions = ["jpeg", "xmp"]
        session.load(nested)
        XCTAssertTrue(spin { !session.isLoading })
        XCTAssertEqual(session.selectedExtensions, ["jpeg", "xmp"])
        XCTAssertTrue(session.items.isEmpty)
        XCTAssertEqual(counts(), ["png": 1])
        session.selectedExtensions = []
        XCTAssertEqual(session.items.map(\.name), ["唯一.png"])

        session.load(directory)
        XCTAssertTrue(spin { !session.isLoading })
        XCTAssertEqual(counts(), all)
        session.selectedExtensions = ["jpeg"]
        session.forget([directory.appendingPathComponent("街拍.jpg")])
        XCTAssertEqual(counts()["jpg"], 1, "移走目前不可见的文件也应更新后缀计数")
        session.forget([directory.appendingPathComponent("旅行.JPEG")])
        XCTAssertNil(counts()["jpeg"])
        XCTAssertTrue(session.items.allSatisfy(\.isDirectory))
        XCTAssertTrue(session.selection.isEmpty, "最后一张匹配的文件移走后不得转选文件夹")
        XCTAssertEqual(session.selectedExtensions, ["jpeg"])
    }
}

/// Opening folders and photos, and the navigation history.
final class DirectoryNavigationTests: NavigationTestCase {
    @MainActor
    func testFinderOpensJustExportedPhotoEvenWhenOldFiltersHideIt() throws {
        let b = BrowserController()
        b.showWindow(nil)
        defer { b.window?.orderOut(nil) }
        let folder = root.appendingPathComponent("新拍 一组", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let other = try writeJPEG(folder.appendingPathComponent("Other.jpeg"))
        DirectoryIndexCache.shared.store(try MediaEnumerator.scan(folder), for: folder)
        b.open(library)
        XCTAssertTrue(spin { !b.scanning })
        b.session.selectedExtensions = ["jpeg"]
        b.session.searchText = "Other"
        let selected = try writeJPEG(folder.appendingPathComponent("新片 #50%.jpg"))
        b.openExternalFiles([selected])
        XCTAssertTrue(spin { b.singleControllerIsVisible && b.canvas.displayedURL == selected })
        XCTAssertEqual(b.deletionTargets, [selected])
        XCTAssertTrue(b.session.searchText.isEmpty)
        XCTAssertTrue(b.session.filters.isEmpty)
        XCTAssertTrue(b.files.contains(other))
        b.goBack()
        XCTAssertEqual(b.session.currentURL, selected)
        XCTAssertTrue(b.gridController.visibleIndexes.contains(b.index))
        b.goBack()
        XCTAssertTrue(spin { !b.scanning && b.session.directory == self.library })
        XCTAssertTrue(b.session.selection.isEmpty)
    }

    @MainActor
    func testFinderBatchSelectsOnlySuppliedFilesInTheFirstDirectoryAndPreservesCompatibleFilters() throws {
        let b = BrowserController()
        b.showWindow(nil)
        defer { b.window?.orderOut(nil) }
        b.switchMode(.list)
        b.session.selectedExtensions = ["jpg"]
        let a = library.appendingPathComponent("Photo1.jpg")
        let c = library.appendingPathComponent("Photo3.jpg")
        let outside = try writeJPEG(root.appendingPathComponent("Photo1.jpg"))
        b.openExternalFiles([c, a, outside])
        XCTAssertTrue(spin { b.session.selection.count == 2 })
        XCTAssertTrue(b.listControllerIsVisible)
        XCTAssertEqual(b.session.selectedExtensions, ["jpg"])
        XCTAssertEqual(Set(b.deletionTargets), [a, c])
        XCTAssertEqual(b.listController.table.selectedRowIndexes, b.session.selection)
        XCTAssertEqual(b.statusTextForTesting, L("仅选中当前文件夹内可用的 %@ 项", "2"))
        b.openExternalFiles([library.appendingPathComponent("ignored.txt")])
        XCTAssertTrue(spin { b.session.current?.name == "ignored.txt" })
        XCTAssertTrue(b.listControllerIsVisible, "不应将系统交来的文件再次交给默认应用")
    }

    @MainActor
    func testLateFinderRequestCannotReplaceAUserSelectionOrNavigation() throws {
        let b = BrowserController()
        b.showWindow(nil)
        defer { b.window?.orderOut(nil) }
        b.open(library)
        XCTAssertTrue(spin { !b.scanning })
        let outside = try writeJPEG(root.appendingPathComponent("new.jpg"))
        b.openExternalFiles([outside])
        b.session.selectFirst()
        let choice = try XCTUnwrap(b.session.currentURL)
        XCTAssertTrue(spin { b.statusTextForTesting.isEmpty })
        XCTAssertEqual(b.session.currentURL, choice)
        XCTAssertEqual(b.session.directory, library)
        b.openExternalFiles([outside])
        let child = library.appendingPathComponent("folder.jpg", isDirectory: true)
        b.open(child)
        XCTAssertTrue(spin { !b.scanning })
        XCTAssertEqual(b.session.directory, child)
        XCTAssertTrue(b.session.selection.isEmpty)
    }

    func testDocumentTypesOnlyAdvertiseAlternateViewers() throws {
        let types = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleDocumentTypes") as? [[String: Any]])
        let identifiers = Set(types.flatMap { $0["LSItemContentTypes"] as? [String] ?? [] })
        XCTAssertTrue(identifiers.isSuperset(of: ["public.jpeg", "public.camera-raw-image", "public.heic",
                                                  "com.apple.quicktime-movie", "public.mpeg-4"]))
        for type in types {
            XCTAssertEqual(type["LSHandlerRank"] as? String, "Alternate")
            XCTAssertEqual(type["CFBundleTypeRole"] as? String, "Viewer")
        }
    }

    @MainActor
    func testFinderOpenEventReplacesAnEarlierRequestAndDoesNotLaunchAnExternalViewer() throws {
        let delegate = AppDelegate()
        let b = BrowserController()
        delegate.browser = b
        defer { b.window?.orderOut(nil) }
        let first = library.appendingPathComponent("Photo1.jpg")
        let target = library.appendingPathComponent("Photo12.jpg")
        delegate.application(NSApp, open: [first])
        delegate.application(NSApp, open: [target])
        XCTAssertTrue(spin { b.singleControllerIsVisible && b.canvas.displayedURL == target })
        XCTAssertEqual(b.deletionTargets, [target])
        delegate.application(NSApp, open: [first, target])
        XCTAssertTrue(spin { b.gridControllerIsVisible && b.session.selection.count == 2 })
        XCTAssertEqual(b.deletionTargets, [first, target])
        delegate.application(NSApp, open: [try XCTUnwrap(URL(string: "https://example.invalid/something.jpg"))])
        XCTAssertEqual(b.deletionTargets, [first, target])
    }

    func testGridDoubleClickKeepsTheFolderAndReturnsToThePhotoVisitedInDetail() throws {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        browser.showWindow(nil)
        defer { window.orderOut(nil) }
        browser.open(library)
        XCTAssertTrue(spin { !browser.scanning && !browser.session.items.isEmpty })
        XCTAssertTrue(browser.session.selection.isEmpty)
        let session = browser.session
        session.searchText = "Photo"
        session.selectedExtensions = ["jpg", "jpeg"]
        session.ascending = false
        let grid = browser.gridController
        grid.setStyle(.square)
        window.layoutIfNeeded()
        let container = try XCTUnwrap(window.contentView)
        let index = 2
        let photo = try XCTUnwrap(session.item(at: index))
        XCTAssertTrue(spin {
            guard let source = grid.transitionSource(at: index, in: container) else { return false }
            return source.imageFrame.width > source.frame.width && abs(source.frame.width - source.frame.height) < 1
        }, "正方形格子的转场应同时保留裁切边界和未裁切的原图比例")
        let source = try XCTUnwrap(grid.transitionSource(at: index, in: container))
        let clickPoint = container.convert(NSPoint(x: source.frame.midX, y: source.frame.midY), to: nil)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: clickPoint,
            modifierFlags: [], timestamp: 1, windowNumber: window.windowNumber, context: nil, eventNumber: 1,
            clickCount: 2, pressure: 1))
        let offset = grid.collection.visibleRect.minY
        let zoom = grid.zoom
        grid.collection.mouseDown(with: event)
        XCTAssertTrue(browser.singleControllerIsVisible)
        XCTAssertEqual(session.currentURL, photo.url)
        XCTAssertTrue(spin { browser.canvas.displayedURL == photo.url })
        browser.step(1)
        let visited = try XCTUnwrap(session.item(at: index + 1))
        XCTAssertTrue(spin { browser.canvas.displayedURL == visited.url })
        browser.goBack()
        window.layoutIfNeeded()
        XCTAssertTrue(browser.gridControllerIsVisible)
        XCTAssertEqual(session.currentURL, visited.url)
        XCTAssertEqual(session.directory, library)
        XCTAssertEqual(session.searchText, "Photo")
        XCTAssertEqual(session.selectedExtensions, ["jpg", "jpeg"])
        XCTAssertFalse(session.ascending)
        XCTAssertEqual(grid.zoom, zoom)
        XCTAssertEqual(grid.style, .square)
        XCTAssertEqual(grid.collection.visibleRect.minY, offset, accuracy: 0.5, "当前照片已可见时不移动视口")
    }

    func testReturningFromDistantDetailRevealsTheVisitedRowOrTile() throws {
        let source = library.appendingPathComponent("Photo1.jpg")
        for i in 13...110 {
            try fm.copyItem(at: source, to: library.appendingPathComponent("Photo\(i).jpg"))
        }
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        browser.showWindow(nil)
        defer { window.orderOut(nil) }
        browser.open(library)
        XCTAssertTrue(spin { !browser.scanning && browser.session.items.count > 100 })
        let session = browser.session
        let first = try XCTUnwrap(session.items.firstIndex { $0.isDisplayable })
        let last = try XCTUnwrap(session.items.lastIndex { $0.isDisplayable })
        for mode in [ViewMode.grid, .list] {
            browser.switchMode(mode)
            session.select(index: first)
            browser.openSelection()
            XCTAssertTrue(browser.singleControllerIsVisible)
            if mode == .list {
                // A resize can notify the mounted table even when detail covers it.
                let list = browser.listController
                list.scrollToOffsetForTesting(1_100)
                list.requestVisibleThumbnails()
                XCTAssertTrue(list.thumbnails.isPausedForTesting, "隐藏列表不能因视口变化重新启动预读")
            }
            press(119, on: browser)
            XCTAssertEqual(session.selection.first, last)
            browser.goBack()
            window.layoutIfNeeded()
            XCTAssertEqual(session.selection.first, last)
            switch mode {
            case .grid:
                XCTAssertTrue(browser.gridControllerIsVisible)
                XCTAssertTrue(browser.gridController.visibleIndexes.contains(last))
            case .list:
                XCTAssertTrue(browser.listControllerIsVisible)
                let table = browser.listController.table
                XCTAssertTrue(table.rect(ofRow: last).intersects(table.visibleRect))
            case .single: XCTFail("详情不能作为返回目的地")
            }
        }
    }

    func testOpeningAFolderAndNavigatingBackForwardAndUp() throws {
        let browser = try makeSingle()
        defer { browser.window?.orderOut(nil) }
        XCTAssertTrue(spin { !browser.session.items.isEmpty })

        browser.switchMode(.grid)
        browser.window?.contentView?.layoutSubtreeIfNeeded()
        let child = library.appendingPathComponent("folder.jpg", isDirectory: true)
        browser.session.select(child)
        XCTAssertEqual(browser.session.current?.url, child,
                       "选中的目录在照片旁边仍然是当前项")
        browser.session.ascending = false
        XCTAssertEqual(browser.session.current?.url, child, "排序应当保留选中的目录")
        browser.session.ascending = true

        let collection = browser.gridController.collection
        browser.window?.contentView?.layoutSubtreeIfNeeded()
        let childIndex = try XCTUnwrap(browser.session.index(of: child))
        let childPath = IndexPath(item: childIndex, section: 0)
        XCTAssertTrue(spin { collection.item(at: childPath) != nil },
                      "用于鼠标命中的目录格子必须存在")
        let tile = try XCTUnwrap(collection.item(at: childPath)).view
        let sameTile = tile
        browser.session.select(index: childIndex)
        XCTAssertTrue(collection.item(at: childPath)?.view === sameTile,
                      "选中不应当销毁两次点击之间的格子")

        let location = tile.convert(NSPoint(x: tile.bounds.midX, y: tile.bounds.midY), to: nil)
        let doubleClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: location, modifierFlags: [], timestamp: 1,
            windowNumber: browser.window!.windowNumber, context: nil, eventNumber: 1,
            clickCount: 2, pressure: 1))
        collection.mouseDown(with: doubleClick)
        XCTAssertTrue(spin { !browser.scanning && browser.session.directory == child },
                      "真实的网格双击应当打开选中的目录")
        XCTAssertTrue(browser.session.items.isEmpty,
                      "打开空的子目录不应当用别的照片顶替")

        browser.goBack()
        XCTAssertTrue(spin { !browser.scanning && browser.session.directory == library },
                      "返回应当回到上级列表")
        browser.goForward()
        XCTAssertTrue(spin { !browser.scanning && browser.session.directory == child },
                      "前进应当恢复子目录")
        browser.goUp()
        XCTAssertTrue(spin { !browser.scanning && browser.session.directory == library },
                      "上级应当打开父目录")
    }

    func testListActivationOpensFoldersAndReturnsFromPhotoDetail() throws {
        let browser = try makeSingle()
        defer { browser.window?.orderOut(nil) }
        XCTAssertTrue(spin { !browser.session.items.isEmpty })

        let child = library.appendingPathComponent("folder.jpg", isDirectory: true)
        browser.switchMode(.list)
        browser.listController.openItem(at: try XCTUnwrap(browser.session.index(of: child)))
        XCTAssertTrue(spin { !browser.scanning && browser.session.directory == child },
                      "列表里激活目录应当打开它")
        browser.goBack()
        XCTAssertTrue(spin { !browser.scanning && browser.session.directory == library },
                      "应当回到照片夹具")

        let photoIndex = try XCTUnwrap(browser.session.items.firstIndex { $0.isDisplayable }) + 1
        let photo = try XCTUnwrap(browser.session.item(at: photoIndex))
        let content = try XCTUnwrap(browser.window?.contentView)
        browser.window?.layoutIfNeeded()
        XCTAssertTrue(spin { browser.listController.transitionSource(at: photoIndex, in: content) != nil })
        let source = try XCTUnwrap(browser.listController.transitionSource(at: photoIndex, in: content))
        XCTAssertEqual(source.frame, source.imageFrame)
        XCTAssertLessThanOrEqual(source.frame.width, 22.1, "列表转场应从缩略图本身展开")
        XCTAssertLessThan(source.frame.height, source.frame.width)
        let folderOffset = browser.listController.scrollOffsetForTesting
        browser.listController.openItem(at: photoIndex)
        XCTAssertEqual(browser.session.current?.url, photo.url, "激活文件应当先把它选中")
        XCTAssertTrue(browser.singleControllerIsVisible)
        XCTAssertTrue(spin { browser.canvas.displayedURL == photo.url })
        browser.goBack()
        XCTAssertTrue(browser.listControllerIsVisible)
        XCTAssertEqual(browser.session.directory, library)
        XCTAssertEqual(browser.session.currentURL, photo.url)
        XCTAssertEqual(browser.listController.scrollOffsetForTesting, folderOffset, accuracy: 0.5)
        browser.goForward()
        XCTAssertTrue(spin { !browser.scanning && browser.session.directory == child },
                      "查看照片不得修改之前的文件夹前进历史")
        browser.goUp()
        XCTAssertTrue(spin { !browser.scanning && browser.session.directory == library })
    }

    func testMultipleSelectionSurvivesSortingInTheGrid() throws {
        let browser = try makeSingle()
        defer { browser.window?.orderOut(nil) }
        XCTAssertTrue(spin { !browser.session.items.isEmpty })

        browser.switchMode(.grid)
        let photoIndex = try XCTUnwrap(browser.session.items.firstIndex { $0.isDisplayable })
        browser.session.setSelection(IndexSet(integersIn: photoIndex...photoIndex + 1))
        XCTAssertEqual(browser.session.selection.count, 2, "网格应当保持多选")
        browser.session.ascending = false
        XCTAssertEqual(browser.session.selection.count, 2,
                       "排序应当按 URL 保留多选")
    }

    func testContextOpenTargetsClickedPhotoAndRestoresMultipleSelection() throws {
        let browser = BrowserController()
        browser.showWindow(nil)
        defer { browser.window?.orderOut(nil) }
        browser.open(library)
        XCTAssertTrue(spin { !browser.scanning && !browser.session.items.isEmpty })
        XCTAssertTrue(browser.session.selection.isEmpty)
        let session = browser.session
        let first = try XCTUnwrap(session.items.firstIndex { $0.isDisplayable })
        let clicked = try XCTUnwrap(session.item(at: first + 2))
        let selected = IndexSet([first, first + 2])
        session.setSelection(selected)
        let menu = MediaContextMenu.make(browser: browser, clickedItem: clicked)
        XCTAssertEqual(menu.items.filter { $0.title == "打开" }.count, 1)
        let open = try XCTUnwrap(menu.item(withTitle: "打开"))
        let action = try XCTUnwrap(open.action)
        XCTAssertTrue(NSApp.sendAction(action, to: open.target, from: open))
        XCTAssertTrue(browser.singleControllerIsVisible)
        XCTAssertEqual(session.currentURL, clicked.url)
        XCTAssertEqual(browser.deletionTargets, [clicked.url])
        let detail = MediaContextMenu.make(browser: browser, clickedItem: clicked)
        XCTAssertNil(detail.item(withTitle: "打开"))
        XCTAssertNotNil(detail.item(withTitle: "打开方式"))
        XCTAssertNotNil(detail.item(withTitle: "快速查看"))
        browser.goBack()
        XCTAssertTrue(browser.gridControllerIsVisible)
        XCTAssertEqual(session.selection, selected)
    }
}

/// Keeping the search field focused, and swapping between directories that hold the same number
/// of files — the case where a stale thumbnail used to survive.
final class SearchFocusAndEqualCountTests: NavigationTestCase {

    func testSearchFieldKeepsFocusAndEqualCountDirectoriesSwap() throws {
        let browser = try makeSingle()
        defer { browser.window?.orderOut(nil) }
        XCTAssertTrue(spin { !browser.session.items.isEmpty })

        browser.goBack()
        browser.focusSearch()
        let editor = try XCTUnwrap(browser.window?.firstResponder as? NSTextView,
                                   "搜索框应当成为文本编辑器")
        browser.session.searchText = "Photo"
        XCTAssertTrue(browser.window?.firstResponder === editor,
                      "筛选不应当抢走文本编辑器的焦点")
        browser.session.searchText = ""

        let equalA = root.appendingPathComponent("EqualA", isDirectory: true)
        let equalB = root.appendingPathComponent("EqualB", isDirectory: true)
        try fm.createDirectory(at: equalA, withIntermediateDirectories: true)
        try fm.createDirectory(at: equalB, withIntermediateDirectories: true)
        try writeJPEG(equalA.appendingPathComponent("a.jpg"), width: 1200, height: 800)
        try writeJPEG(equalB.appendingPathComponent("b.jpg"), width: 800, height: 1200)

        browser.open(equalA)
        XCTAssertTrue(spin { !browser.scanning && browser.session.items.map(\.name) == ["a.jpg"] })
        XCTAssertNil(browser.session.current)
        browser.session.select(index: 0)
        XCTAssertEqual(browser.session.current?.name, "a.jpg")
        browser.openSelection()
        XCTAssertTrue(spin { !browser.scanning
                        && browser.canvas.displayedURL?.lastPathComponent == "a.jpg" },
                      "第一个单图目录应当显示它自己的文件")
        browser.open(equalB)
        XCTAssertTrue(spin { !browser.scanning && browser.session.items.map(\.name) == ["b.jpg"] })
        XCTAssertNil(browser.session.current)
        XCTAssertTrue(browser.gridControllerIsVisible, "切换目录后应回到浏览")
        browser.session.select(index: 0)
        XCTAssertEqual(browser.session.current?.name, "b.jpg")
        browser.openSelection()
        XCTAssertTrue(spin {
            !browser.scanning
                && browser.canvas.displayedURL?.lastPathComponent == "b.jpg"
                && browser.canvas.displayedImage.map { $0.height > $0.width } == true
        }, "同数量目录应当显示新的竖图像素，而不是旧的横图")

        browser.switchMode(.grid)
        XCTAssertTrue(spin {
            browser.gridController.thumbnails.preview(at: 0).map { $0.image.height > $0.image.width } == true
        }, "网格在第二个目录里应当使用竖图缩略图")
        browser.open(equalA)
        XCTAssertTrue(spin {
            !browser.scanning
                && browser.gridController.thumbnails.preview(at: 0).map { $0.image.width > $0.image.height } == true
        }, "同数量的网格切换应当把缩略图换成横图")

        browser.open(library)
        XCTAssertTrue(spin { !browser.scanning && browser.session.items.count == 14 },
                      "导航回归之后应当恢复照片夹具")
    }

    func testMouseSideButtonsNavigateDirectoriesAndExitSinglePhotoPreview() throws {
        let folderA = root.appendingPathComponent("SideNavA", isDirectory: true)
        let folderB = root.appendingPathComponent("SideNavB", isDirectory: true)
        try fm.createDirectory(at: folderA, withIntermediateDirectories: true)
        try fm.createDirectory(at: folderB, withIntermediateDirectories: true)
        try writeJPEG(folderA.appendingPathComponent("one.jpg"), width: 640, height: 480)
        try writeJPEG(folderB.appendingPathComponent("two.jpg"), width: 640, height: 480)

        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        browser.showWindow(nil)
        defer { window.orderOut(nil) }

        browser.switchMode(.grid)
        browser.open(folderA)
        XCTAssertTrue(spin { !browser.scanning && browser.session.directory?.standardizedFileURL == folderA.standardizedFileURL })
        browser.open(folderB)
        XCTAssertTrue(spin { !browser.scanning && browser.session.directory?.standardizedFileURL == folderB.standardizedFileURL })

        func sendMouseSideButton(_ buttonNumber: UInt32) throws {
            let button = try XCTUnwrap(CGMouseButton(rawValue: buttonNumber))
            let downCG = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .otherMouseDown,
                                               mouseCursorPosition: .zero, mouseButton: button))
            let upCG = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .otherMouseUp,
                                             mouseCursorPosition: .zero, mouseButton: button))
            window.sendEvent(try XCTUnwrap(NSEvent(cgEvent: downCG)))
            window.sendEvent(try XCTUnwrap(NSEvent(cgEvent: upCG)))
        }

        // 1. 进入大图预览后按鼠标返回侧键（button 3）：先退回当前目录的缩略图墙，不直接跳出当前目录。
        browser.session.selectFirst()
        browser.openSelection()
        XCTAssertTrue(browser.singleControllerIsVisible)
        try sendMouseSideButton(3)
        XCTAssertTrue(browser.gridControllerIsVisible, "大图中按鼠标返回侧键应先退回缩略图墙")
        XCTAssertEqual(browser.session.directory?.standardizedFileURL, folderB.standardizedFileURL)

        // 2. 在缩略图墙再按鼠标返回侧键（button 3）：退回上一个目录 folderA。
        try sendMouseSideButton(3)
        XCTAssertTrue(spin { !browser.scanning && browser.session.directory?.standardizedFileURL == folderA.standardizedFileURL })

        // 3. 按鼠标前进侧键（button 4）：重新前进到 folderB。
        try sendMouseSideButton(4)
        XCTAssertTrue(spin { !browser.scanning && browser.session.directory?.standardizedFileURL == folderB.standardizedFileURL })
    }
}

/// 每个用例只操作独立临时目录。取消由分块/子项回调触发，不依赖计时或网络。
final class FileOperationSafetyTests: XCTestCase {
    private let manager = FileManager.default
    private var root: URL!

    override func setUpWithError() throws {
        root = manager.temporaryDirectory.appendingPathComponent("RawGlance-\(UUID())", isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        if let root { try manager.removeItem(at: root) }
    }

    func testRejectsCopyIntoSelfAndSymlinkedDescendants() throws {
        let folder = root.appendingPathComponent("相册", isDirectory: true)
        let child = folder.appendingPathComponent("子目录", isDirectory: true)
        let link = root.appendingPathComponent("跳转", isDirectory: true)
        try manager.createDirectory(at: child, withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: link, withDestinationURL: child)
        for destination in [folder, child, link] {
            XCTAssertThrowsError(try FileOperations.transfer(folder, to: destination, move: false) { _, _, _ in }) {
                XCTAssertTrue($0.localizedDescription.contains("自身"))
            }
        }
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: folder.path), ["子目录"])
        XCTAssertTrue(try manager.contentsOfDirectory(atPath: child.path).isEmpty)
    }

    func testCancellingOneLargeFileCleansCopyAndKeepsOriginal() throws {
        let source = root.appendingPathComponent("原件.raw")
        let target = root.appendingPathComponent("副本.raw")
        let bytes = Data(repeating: 17, count: 5 * 1024 * 1024)
        try bytes.write(to: source)
        var written: Int64 = 0
        XCTAssertThrowsError(try FileOperations.copyTree(source, to: target, removeSource: true,
                                                          cancelled: { written > 0 }) { _, done, _ in
            written = done
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertGreaterThan(written, 0)
        XCTAssertLessThan(written, Int64(bytes.count))
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertFalse(manager.fileExists(atPath: target.path))
    }

    func testCrossVolumeMoveOnlyRemovesVerifiedFilesAndKeepsLaterArrivals() throws {
        let source = root.appendingPathComponent("源", isDirectory: true)
        let target = root.appendingPathComponent("目标", isDirectory: true)
        try manager.createDirectory(at: source, withIntermediateDirectories: false)
        let image = Data("原照片".utf8)
        try image.write(to: source.appendingPathComponent("一.jpg"))
        let incoming = source.appendingPathComponent("新到.jpg")
        // 在第一个源文件移走之后，目录删除之前，模拟另一台机器写入照片。
        XCTAssertThrowsError(try FileOperations.copyTree(source, to: target, removeSource: true, onSourceRemoval: {
            do { try image.write(to: incoming) } catch { XCTFail(error.localizedDescription) }
        }) { _, _, _ in })
        XCTAssertEqual(try Data(contentsOf: incoming), image)
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("一.jpg")), image)
    }

    func testReplacingSourceDuringCopyAndNameCollisionNeverOverwriteOtherFiles() throws {
        let source = root.appendingPathComponent("原件.jpg")
        let target = root.appendingPathComponent("副本.jpg")
        let old = Data("第一版".utf8), replacement = Data("刚刚写入的新照片".utf8)
        try old.write(to: source)
        try replacement.write(to: target)
        XCTAssertThrowsError(try FileOperations.copyTree(source, to: target, removeSource: true) { _, _, _ in })
        XCTAssertEqual(try Data(contentsOf: target), replacement)
        XCTAssertEqual(try Data(contentsOf: source), old)
        try manager.removeItem(at: target)
        XCTAssertThrowsError(try FileOperations.copyTree(source, to: target, removeSource: true) { _, done, _ in
            if done > 0 {
                do { try replacement.write(to: source, options: .atomic) } catch { XCTFail(error.localizedDescription) }
            }
        })
        XCTAssertEqual(try Data(contentsOf: source), replacement)
        XCTAssertFalse(manager.fileExists(atPath: target.path))
    }

    func testCancellingRecursiveDeleteStopsBeforeTheNextChild() throws {
        let folder = root.appendingPathComponent("相册", isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        for index in 0..<3 { try Data().write(to: folder.appendingPathComponent("\(index).jpg")) }
        var removed = 0
        XCTAssertThrowsError(try FileOperations.remove(folder, cancelled: { removed == 1 },
                                                        onRemoval: { removed += 1 }) { _ in }) {
            XCTAssertTrue($0 is CancellationError)
        }
        XCTAssertEqual(removed, 1)
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: folder.path).count, 2)
    }

    func testDropPlanAndClipboardPreserveTheUserChoice() {
        let first = root.appendingPathComponent("A.jpg")
        let second = root.appendingPathComponent("B.jpg")
        let target = root.appendingPathComponent("子目录", isDirectory: true)
        XCTAssertEqual(MediaDrag.plan(urls: [first], to: target, mask: [.copy, .move])?.operation, .copy)
        XCTAssertEqual(MediaDrag.plan(urls: [first], to: target, mask: [.move])?.operation, .move)
        XCTAssertNil(MediaDrag.plan(urls: [first], to: root, mask: [.copy, .move]))
        XCTAssertNil(MediaDrag.plan(urls: [first], to: target, mask: []))

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let clipboard = FileClipboard(pasteboard: pasteboard)
        clipboard.cut([first, second])
        clipboard.didMove([first], from: clipboard.changeCount)
        XCTAssertEqual(clipboard.pending.urls, [second])
        XCTAssertTrue(clipboard.pending.move)
        let old = clipboard.changeCount
        clipboard.copy([first])
        clipboard.didMove([second], from: old)
        XCTAssertEqual(clipboard.pending.urls, [first])
        XCTAssertFalse(clipboard.pending.move)
    }

    func testForcedRescanAndEditsBypassFreshListingWithoutLosingUnfilteredCount() throws {
        let folder = try XCTUnwrap(root)
        let session = BrowserSession()
        let path = folder.appendingPathComponent("一.jpg")
        try Data([1]).write(to: path)
        defer { DirectoryIndexCache.shared.invalidateDirectory(folder) }
        func waitForScan() {
            let deadline = Date().addingTimeInterval(3)
            while session.isLoading && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            XCTAssertFalse(session.isLoading)
            XCTAssertNil(session.loadError)
        }
        session.load(folder)
        waitForScan()
        XCTAssertTrue(session.selection.isEmpty)
        session.select(path)
        XCTAssertEqual(session.currentURL, path)
        try Data([1, 2, 3]).write(to: path)
        session.refresh(trustingCache: false, forceRescan: true)
        waitForScan()
        let item = try XCTUnwrap(session.current)
        XCTAssertEqual(item.size, 3)
        XCTAssertFalse(session.rename(item, to: "../越界.jpg"))
        XCTAssertTrue(session.rename(item, to: "二.jpg"))
        waitForScan()
        XCTAssertEqual(session.current?.name, "二.jpg")
        session.createFolder(named: "新目录")
        waitForScan()
        session.searchText = "未匹配"
        XCTAssertTrue(session.items.isEmpty)
        XCTAssertEqual(Set(session.unfilteredItems.map(\.name)), ["二.jpg", "新目录"])
    }
}

/// Filtering changes row numbers. Verify each file in window coordinates as
/// well as in the model so preserving only the old pixel offset cannot pass.
final class ListFilterViewportTests: WallTestCase {
    @MainActor
    private func middleList() throws -> BrowserController {
        let folder = root.appendingPathComponent("ListFilter", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let sample = try writeJPEG(root.appendingPathComponent("sample.jpg"), width: 72, height: 48)
        for i in 0..<160 {
            let suffix = i.isMultiple(of: 2) ? "keep.jpg" : "skip.jpeg"
            try fm.copyItem(at: sample, to: folder.appendingPathComponent(String(format: "%03d-", i) + suffix))
        }
        let browser = BrowserController()
        browser.showWindow(nil)
        let window = try XCTUnwrap(browser.window)
        window.setContentSize(NSSize(width: 1120, height: 640))
        browser.switchMode(.list)
        browser.open(folder)
        let list = browser.listController
        XCTAssertTrue(spin { !browser.scanning && list.table.numberOfRows == 160 })
        window.layoutIfNeeded()
        let row = list.table.rect(ofRow: 72)
        list.scrollToOffsetForTesting(row.minY + 5 + list.topScrollOffsetForTesting)
        window.layoutIfNeeded()
        XCTAssertEqual(try firstRow(in: list.table), 72)
        return browser
    }

    @MainActor
    private func firstRow(in table: NSTableView) throws -> Int {
        let scroll = try XCTUnwrap(table.enclosingScrollView)
        let visible = BrowserTransitionSource.viewport(of: scroll, in: table)
        let rows = table.rows(in: visible)
        return try XCTUnwrap(rows.length > 0 ? rows.location : nil)
    }

    @MainActor
    func testVisibleSelectedFileKeepsItsWindowPositionAcrossExtensionChanges() throws {
        let browser = try middleList()
        defer { browser.window?.orderOut(nil) }
        let session = browser.session
        let table = browser.listController.table
        session.select(index: 78)
        let photo = try XCTUnwrap(session.currentURL)
        let before = table.convert(table.rect(ofRow: 78), to: nil).midY
        for filtered in [true, false] {
            session.selectedExtensions = filtered ? ["jpg"] : []
            browser.window?.layoutIfNeeded()
            let index = try XCTUnwrap(session.index(of: photo))
            XCTAssertEqual(index, filtered ? 39 : 78)
            XCTAssertEqual(session.currentURL, photo)
            XCTAssertEqual(table.selectedRowIndexes, IndexSet(integer: index))
            XCTAssertEqual(table.convert(table.rect(ofRow: index), to: nil).midY, before, accuracy: 1)
        }
    }

    @MainActor
    func testAnchorPriorityForMissingOffscreenAndFilteredOutSelection() throws {
        let browser = try middleList()
        defer { browser.window?.orderOut(nil) }
        let session = browser.session
        let table = browser.listController.table
        let top = try XCTUnwrap(session.item(at: 72)?.url)
        let distant = try XCTUnwrap(session.item(at: 4)?.url)
        for choice: Int? in [nil, 4] {
            if let choice { session.select(index: choice) } else { session.clearSelection() }
            for filtered in [true, false] {
                session.selectedExtensions = filtered ? ["jpg"] : []
                browser.window?.layoutIfNeeded()
                let anchor = try XCTUnwrap(session.index(of: top))
                XCTAssertLessThanOrEqual(abs(try firstRow(in: table) - anchor), 1)
                XCTAssertEqual(session.currentURL, choice == 4 ? distant : nil)
                XCTAssertEqual(table.selectedRowIndexes, session.selection)
            }
        }

        // The selected JPEG disappears. Its immediate neighbours both survive
        // as JPGs. One should fill the original on-screen row without becoming
        // a target for a subsequent file operation.
        session.select(index: 77)
        let before = table.convert(table.rect(ofRow: 77), to: nil).midY
        let neighbours = try [76, 78].map { try XCTUnwrap(session.item(at: $0)?.url) }
        session.selectedExtensions = ["jpg"]
        browser.window?.layoutIfNeeded()
        let distances = try neighbours.map { url in
            let index = try XCTUnwrap(session.index(of: url))
            return abs(table.convert(table.rect(ofRow: index), to: nil).midY - before)
        }
        XCTAssertLessThanOrEqual(try XCTUnwrap(distances.min()), 1)
        XCTAssertTrue(session.selection.isEmpty)
        XCTAssertTrue(table.selectedRowIndexes.isEmpty)
    }

    @MainActor
    func testClearingEmptyFilenameSearchRestoresTheLastBrowsedFile() throws {
        let browser = try middleList()
        defer { browser.window?.orderOut(nil) }
        let session = browser.session
        let list = browser.listController
        session.searchText = "-keep"
        browser.window?.layoutIfNeeded()
        XCTAssertEqual(list.table.numberOfRows, 80)
        // Move within the results, so restoring the position before the first
        // search would jump to a different file.
        let row = list.table.rect(ofRow: 21)
        list.scrollToOffsetForTesting(row.minY + 5 + list.topScrollOffsetForTesting)
        let top = try XCTUnwrap(session.item(at: firstRow(in: list.table))?.url)
        session.searchText = "-keep-missing"
        browser.window?.layoutIfNeeded()
        XCTAssertEqual(list.table.numberOfRows, 0)
        session.searchText = ""
        browser.window?.layoutIfNeeded()
        XCTAssertEqual(list.table.numberOfRows, 160)
        let restored = try XCTUnwrap(session.index(of: top))
        XCTAssertLessThanOrEqual(abs(try firstRow(in: list.table) - restored), 1)
        XCTAssertTrue(session.selection.isEmpty)
        XCTAssertTrue(list.table.selectedRowIndexes.isEmpty)
    }
}
