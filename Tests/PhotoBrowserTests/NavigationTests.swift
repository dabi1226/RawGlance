import XCTest
import AppKit
import ImageIO
import UniformTypeIdentifiers
@testable import PhotoBrowser
@testable import PhotoBrowserCore

/// The window, the four view modes, and the listing rules behind them.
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

    /// Opens the fixture in the single-photo view and waits for the first image to appear.
    func makeSingle(showing folder: URL? = nil) throws -> BrowserController {
        let browser = BrowserController()
        browser.showWindow(nil)
        browser.window?.contentView?.layoutSubtreeIfNeeded()
        browser.switchMode(.single)
        browser.open(folder ?? library)
        XCTAssertTrue(spin { browser.displayedIndex != nil || !browser.session.items.isEmpty },
                      "窗口必须先枚举目录")
        return browser
    }
}

final class AddressBarTests: WallTestCase {
    func testTypedAddressKeepsCurrentFolderOnFailureAndRecordsSuccessfulNavigation() throws {
        let destination = root.appendingPathComponent("相册 11", isDirectory: true)
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        browser.showWindow(nil)
        window.setContentSize(BrowserController.openingSize)
        defer { window.orderOut(nil) }
        browser.open(library)
        XCTAssertTrue(spin { !browser.scanning && browser.session.currentURL != nil })
        window.layoutIfNeeded()
        let selected = browser.session.currentURL
        let toolbar = try XCTUnwrap(window.toolbar)
        XCTAssertFalse(toolbar.items.contains { $0.itemIdentifier == .folderPath },
                       "路径栏已移至底部状态栏，顶部工具栏不应再放路径栏")
        XCTAssertFalse(toolbar.items.contains { $0.itemIdentifier == .navigationUp },
                       "顶部工具栏只保留返回/前进，不再放上一级按钮")
        let address = browser.addressBarForTesting
        XCTAssertTrue(address.window === window, "底部路径栏必须装进实际窗口")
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

    func testWindowEnumeratesAndDisplaysTheFirstPhoto() throws {
        let browser = try makeSingle()
        defer { browser.window?.orderOut(nil) }

        XCTAssertTrue(spin { browser.displayedIndex != nil }, "窗口应当枚举并显示一张图片")
        XCTAssertEqual(browser.session.current?.name, "Photo1.jpg",
                       "选中项应当落在第一张可显示的照片上，而不是目录或非媒体文件")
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

        let hitsBefore = browser.pipeline.cacheHits
        let secondPhotoIndex = try XCTUnwrap(
            browser.session.items.indices.first { $0 > firstPhotoIndex
                && browser.session.items[$0].isDisplayable },
            "第一张照片之后必须还有一张可显示的照片")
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
                      "大图模式应当直接选中并解码目录中的第一张 RAW 照片")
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
        XCTAssertTrue(browser.singleControllerIsVisible, "网格里按空格应立即进入内建大图+胶片带预览")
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

        // 放大到 2x 后：第一次 Esc 先复位缩放适应窗口，第二次 Esc 退出预览回到缩略图墙。
        XCTAssertTrue(spin { browser.canvas.displayedImage != nil })
        browser.canvas.setZoom(2.0)
        XCTAssertEqual(browser.canvas.zoom, 2.0, accuracy: 0.01)
        press(53, on: browser) // Esc #1 -> zoom 1
        XCTAssertTrue(browser.singleControllerIsVisible, "放大状态下第一次 Esc 只复位缩放")
        XCTAssertEqual(browser.canvas.zoom, 1.0, accuracy: 0.01)
        press(53, on: browser) // Esc #2 -> exit back to grid
        XCTAssertTrue(browser.gridControllerIsVisible, "未放大状态下按 Esc 必须退回缩略图墙")

        // 再次进入后按空格也能一键退回缩略图墙。
        browser.switchMode(.single)
        XCTAssertTrue(browser.singleControllerIsVisible)
        press(49, on: browser) // Space -> exit back to grid on still photo
        XCTAssertTrue(browser.gridControllerIsVisible, "静态照片预览下按空格应秒退回之前的浏览视图")
    }
}

/// The four modes and what each one installs.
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

    func testFilteringSortingAndSearch() throws {
        let browser = try makeSingle()
        defer { browser.window?.orderOut(nil) }

        browser.session.filter = .videos
        XCTAssertTrue(browser.session.items.allSatisfy { $0.isDirectory },
                      "视频筛选应当藏起照片，但保留可进入的目录")
        browser.session.filter = .all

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
}

/// Opening folders and photos, and the navigation history.
final class DirectoryNavigationTests: NavigationTestCase {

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

    func testListActivationOpensFoldersAndHandsFilesToTheSystem() throws {
        let browser = try makeSingle()
        defer { browser.window?.orderOut(nil) }
        XCTAssertTrue(spin { !browser.session.items.isEmpty })

        let child = library.appendingPathComponent("folder.jpg", isDirectory: true)
        browser.switchMode(.list)
        browser.listController.openItem(at: try XCTUnwrap(browser.session.index(of: child)))
        XCTAssertTrue(spin { !browser.scanning && browser.session.directory == child },
                      "列表里激活目录应当打开它")
        browser.goUp()
        XCTAssertTrue(spin { !browser.scanning && browser.session.directory == library },
                      "应当回到照片夹具")

        // 双击是访达那一套语义：文件交给系统默认应用，应用自己不进大图（README「使用」一节）。
        // 想在大图里看，用工具栏的视图切换或右键「在大图中打开」。
        let photoIndex = try XCTUnwrap(browser.session.items.firstIndex { $0.isDisplayable })
        let photo = try XCTUnwrap(browser.session.item(at: photoIndex))
        browser.listController.openItem(at: photoIndex)
        XCTAssertEqual(browser.session.current?.url, photo.url, "激活文件应当先把它选中")
        XCTAssertFalse(browser.singleControllerIsVisible,
                       "文件交给系统默认应用打开，不自己切大图")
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
}

/// Keeping the search field focused, and swapping between directories that hold the same number
/// of files — the case where a stale thumbnail used to survive.
final class SearchFocusAndEqualCountTests: NavigationTestCase {

    func testSearchFieldKeepsFocusAndEqualCountDirectoriesSwap() throws {
        let browser = try makeSingle()
        defer { browser.window?.orderOut(nil) }
        XCTAssertTrue(spin { !browser.session.items.isEmpty })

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

        browser.switchMode(.single)
        browser.open(equalA)
        XCTAssertTrue(spin { !browser.scanning
                        && browser.canvas.displayedURL?.lastPathComponent == "a.jpg" },
                      "第一个单图目录应当显示它自己的文件")
        browser.open(equalB)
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
        browser.switchMode(.single)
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
