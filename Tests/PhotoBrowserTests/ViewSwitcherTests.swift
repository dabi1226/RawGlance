import XCTest
import AppKit
@testable import PhotoBrowser
@testable import PhotoBrowserCore

/// The toolbar's view switcher must always show the mode that is actually installed.
///
/// The Liquid Glass group hosts AppKit's segmented control and its selected state.
final class ViewSwitcherTests: XCTestCase {

    @MainActor
    func testVibrantMaterialKeepsControlSizeAndReplacesOldContent() {
        let material = vibrantControlMaterial()
        material.cornerRadius = 18
        let previous = NSView()
        material.contentView = previous
        let control = NSView()
        control.widthAnchor.constraint(equalToConstant: 184).isActive = true
        control.heightAnchor.constraint(equalToConstant: 36).isActive = true
        material.contentView = control
        XCTAssertNil(previous.superview)
        XCTAssertTrue(control.superview === material)
        XCTAssertEqual(material.fittingSize.width, 184, accuracy: 0.01)
        XCTAssertEqual(material.fittingSize.height, 36, accuracy: 0.01)
        XCTAssertEqual(material.layer?.cornerRadius, 18)
    }

    @MainActor
    func testSearchFieldKeepsTextBetweenButtonsWhenFocusedAndCleared() throws {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        browser.showWindow(nil)
        defer { window.orderOut(nil) }
        window.setContentSize(NSSize(width: 1210, height: 580))
        window.makeKeyAndOrderFront(nil)
        window.layoutIfNeeded()
        let toolbar = try XCTUnwrap(window.toolbar)
        let item = try XCTUnwrap(toolbar.items.first { $0.itemIdentifier == .photoSearch } as? GlassSearchToolbarItem)
        let field = try XCTUnwrap(item.glass.contentView?.subviews.compactMap { $0 as? NSSearchField }.first)
        let neighbor = try XCTUnwrap(toolbar.items.first { $0.itemIdentifier == .contentFilter }?.view)
        let neighborX = neighbor.convert(neighbor.bounds, to: nil).minX
        let original = field.convert(field.bounds, to: nil)
        XCTAssertTrue(field.isBezeled, "无边框搜索框获焦时编辑器会压到放大镜上")
        XCTAssertNotEqual(field.focusRingType, .none)

        func checkGeometry(filled: Bool) throws {
            window.layoutIfNeeded()
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            // 编辑器包含文字容器的留白。行首按文字起点测量，右端按可视区外沿测量。
            let rect = editor.convert(editor.visibleRect, to: field)
            let padding = try XCTUnwrap(editor.textContainer).lineFragmentPadding
            let startX = rect.minX + editor.textContainerOrigin.x + padding
            XCTAssertGreaterThanOrEqual(startX, field.searchButtonBounds.maxX - 1,
                                        "实际编辑区域不得覆盖放大镜")
            if filled {
                XCTAssertGreaterThan(field.cancelButtonBounds.width, 0)
                XCTAssertLessThanOrEqual(rect.maxX, field.cancelButtonBounds.minX + 1,
                                         "长文件名不应侵入清除按钮")
            } else {
                let caret = editor.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
                let local = field.convert(window.convertFromScreen(caret), from: nil)
                XCTAssertGreaterThanOrEqual(local.minX, field.searchButtonBounds.maxX - 1,
                                            "空搜索框的实际插入点不得落在图标内")
            }
            let current = field.convert(field.bounds, to: nil)
            XCTAssertEqual(current.minX, original.minX, accuracy: 0.5)
            XCTAssertEqual(current.width, original.width, accuracy: 0.5)
            XCTAssertEqual(neighbor.convert(neighbor.bounds, to: nil).minX, neighborX, accuracy: 0.5)
        }

        browser.focusSearch()
        try checkGeometry(filled: false)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        let query = "夏日照片_2026_ABC_12345678901234567890"
        editor.insertText(query, replacementRange: editor.selectedRange())
        XCTAssertEqual(field.stringValue, query)
        try checkGeometry(filled: true)
        editor.selectAll(nil)
        editor.deleteBackward(nil)
        XCTAssertTrue(field.stringValue.isEmpty)
        try checkGeometry(filled: false)
    }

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

        for mode: ViewMode in [.list, .grid, .list, .grid] {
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
            XCTAssertEqual(zoomControl.isEnabled, mode != .list, "列表下缩放按钮置灰保留原位，网格下启用")
            XCTAssertEqual(styleControl.isEnabled, mode == .grid, "非网格模式下排列按钮置灰保留原位")
        }

        for filter: Set<String> in [["arw"], ["jpg", "jpeg"], ["xmp"], ["manycharacters"], [], [""]] {
            browser.session.selectedExtensions = filter
            browser.refreshUI()
            let now = try snapshotFrames()
            for (id, baseRect) in baseline {
                let rect = try XCTUnwrap(now[id])
                XCTAssertEqual(rect.minX, baseRect.minX, accuracy: 0.5,
                               "切换筛选 \(filter) 时 \(id.rawValue) 水平位置跳动了")
                XCTAssertEqual(rect.width, baseRect.width, accuracy: 0.5,
                               "切换筛选 \(filter) 时 \(id.rawValue) 宽度变化了")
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
        if #available(macOS 27.0, *) {
            XCTAssertTrue((glassItem.glass as? NSGlassEffectView)?.effectIsInteractive == true)
        } else if #available(macOS 26.0, *) {
            XCTAssertTrue(glassItem.glass is NSGlassEffectView)
        } else {
            XCTAssertTrue(glassItem.glass is NSVisualEffectView)
        }
        XCTAssertEqual(item.menuFormRepresentation?.submenu?.items.map(\.title), ViewMode.browsingModes.map(\.title))
        let control = glassItem.control
        XCTAssertEqual(control.segmentCount, 2, "浏览切换器只放列表和缩略图")
        XCTAssertEqual(ViewMode.browsingModes, [.list, .grid])
        return control
    }

    func testSwitcherShowsTheModeThatIsInstalled() throws {
        let browser = BrowserController()
        browser.showWindow(nil)
        browser.window?.contentView?.layoutSubtreeIfNeeded()

        for mode in ViewMode.browsingModes {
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

        for mode in ViewMode.browsingModes {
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

/// 在独立夹具里检查操作范围，不对真实文件执行删除，也不改系统剪贴板。
final class BrowserInteractionTests: WallTestCase {
    @MainActor
    func testRapidInspectorSelectionRetiresIntermediateReadsButKeepsAnExplicitRequest() throws {
        try XCTSkipUnless(ExifTool.isAvailable)
        let files = try MediaEnumerator.scan(library).filter(\.isPhoto)
        let first = try XCTUnwrap(files.first)
        let last = try XCTUnwrap(files.last)
        let explicit = files[3]
        let inspector = InspectorView(frame: NSRect(x: 0, y: 0, width: 360, height: 720))
        let preview = try PreviewDecoder.decode(url: first.url, maxPixelSize: 128).image
        inspector.previewImageProvider = { _ in preview }
        var displayed: [URL] = []
        inspector.onMetadataLoaded = { item, _ in displayed.append(item.url) }
        var explicitCompleted = false
        for item in files {
            inspector.show(item: item)
            if item == explicit {
                MetadataStore.shared.requestRaw(for: item.url, stamp: item.version) { text in
                    explicitCompleted = !text.isEmpty
                }
            }
        }
        XCTAssertTrue(spin { explicitCompleted && displayed == [last.url] })
        for skipped in files.dropFirst().dropLast() where skipped != explicit {
            XCTAssertFalse(MetadataStore.shared.isCached(skipped.url), "不应排队提取已翻过的 \(skipped.name)")
        }
        XCTAssertTrue(MetadataStore.shared.isCached(explicit.url))
        XCTAssertTrue(MetadataStore.shared.isCached(last.url))
    }

    func testPreviewScopesActionsAndRestoresMultiSelectionByURL() throws {
        let browser = BrowserController()
        browser.showWindow(nil)
        defer { browser.window?.orderOut(nil) }
        browser.open(library)
        XCTAssertTrue(spin { !browser.scanning })
        let session = browser.session
        let indexes = IndexSet(session.items.indices.filter { session.items[$0].kind == .image }.prefix(3))
        session.setSelection(indexes)
        let selected = Set(session.selectedItems.map(\.url))
        XCTAssertEqual(selected.count, 3)
        let current = try XCTUnwrap(session.currentURL)
        browser.switchMode(.single)
        XCTAssertEqual(browser.deletionTargets, [current])
        XCTAssertEqual(session.selection.count, 1)
        browser.selectAllItems()
        XCTAssertEqual(session.selection.count, 1)
        XCTAssertEqual(browser.zoomSegmentToolTipsForTesting, ["缩小照片", "放大照片"])
        browser.step(1)
        XCTAssertEqual(browser.deletionTargets, [try XCTUnwrap(session.currentURL)])
        session.ascending.toggle()
        let back = try XCTUnwrap(browser.toolbarForTesting?.items.first { $0.itemIdentifier == .navigationBack })
        XCTAssertTrue(browser.validateToolbarItem(back))
        browser.goBack()
        XCTAssertTrue(browser.gridControllerIsVisible)
        XCTAssertEqual(Set(browser.deletionTargets), selected)
        XCTAssertFalse(browser.validateToolbarItem(back))
        XCTAssertEqual(browser.zoomSegmentToolTipsForTesting, ["缩小缩略图", "放大缩略图"])
    }

    @MainActor
    func testEmptySearchAndFolderInfoUseDifferentScopes() throws {
        let browser = BrowserController()
        let empty = library.appendingPathComponent("folder.jpg", isDirectory: true)
        let nested = empty.appendingPathComponent("nested.xmp")
        try Data(repeating: 0, count: 617).write(to: nested)
        browser.open(library)
        defer { FileInfoWindowController.shared.closeForTesting(); browser.window?.orderOut(nil) }
        XCTAssertTrue(spin { !browser.scanning })
        let direct = browser.session.items.filter { !$0.isDirectory }
        let total = direct.reduce(Int64(617)) { $0 + $1.size }
        browser.session.searchText = "no-such-frame"
        XCTAssertEqual(browser.emptyTitleForTesting, "没有搜索结果")
        XCTAssertTrue(browser.session.items.isEmpty)
        browser.showCurrentFolderInfo()
        let info = FileInfoWindowController.shared
        XCTAssertTrue(spin { !info.measuringForTesting })
        let fields = Dictionary(uniqueKeysWithValues: info.summaryFieldsForTesting)
        // 还要包含夹具中的隐藏文件和子目录里的 XMP，不能拿筛选后的空列表算大小。
        XCTAssertEqual(fields["包含"], "\(direct.count + 2) 个文件、1 个文件夹")
        XCTAssertTrue(fields["大小"]?.contains(NumberFormatter.localizedString(from: NSNumber(value: total),
                                                                            number: .decimal)) == true, "\(fields)")
        try fm.removeItem(at: nested)
        browser.open(empty)
        XCTAssertTrue(spin { !browser.scanning })
        XCTAssertEqual(browser.emptyTitleForTesting, "文件夹为空")
        let other = root.appendingPathComponent("仅图片", isDirectory: true)
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        try writeJPEG(other.appendingPathComponent("image.jpg"))
        browser.session.selectedExtensions = ["arw"]
        browser.open(other)
        XCTAssertTrue(spin { !browser.scanning })
        XCTAssertEqual(browser.emptyTitleForTesting, "没有符合筛选条件的项目")
    }

    func testCopyMetadataAfterClosingInspectorUsesCurrentFile() throws {
        try XCTSkipUnless(ExifTool.isAvailable)
        let browser = BrowserController()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); browser.window?.orderOut(nil) }
        browser.showWindow(nil)
        browser.open(library)
        XCTAssertTrue(spin { !browser.scanning })
        let photos = browser.session.items.filter { $0.kind == .image }
        let first = try XCTUnwrap(photos.first)
        let second = try XCTUnwrap(photos.last)
        browser.session.select(first.url)
        browser.toggleInspector()
        XCTAssertTrue(spin { browser.inspector.rowCountForTesting > 2 })
        browser.toggleInspector()
        browser.session.select(second.url)
        browser.copySelectedMetadata(to: board)
        XCTAssertTrue(spin { board.string(forType: .string)?.contains(second.name) == true })
        XCTAssertFalse(board.string(forType: .string)?.contains(first.name) == true)
        browser.session.select(photos[2].url)
        browser.copySelectedMetadata(to: board)
        board.clearContents()
        board.setString("新的剪贴板", forType: .string)
        XCTAssertTrue(spin { MetadataStore.shared.isCached(photos[2].url) })
        XCTAssertEqual(board.string(forType: .string), "新的剪贴板")
    }

    @MainActor
    func testMemoryModeIsDraftedAndAppliedIndependentlyOfPressure() throws {
        let name = "CacheMemoryModeTest.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let key = ThumbnailMemoryStore.memoryBudgetKey
        let cache = ThumbnailCache(root: root.appendingPathComponent("thumbs"), byteLimit: 0)
        let index = DirectoryIndexCache(root: root.appendingPathComponent("listing"), persistsToDisk: false)
        let memory = ThumbnailMemoryStore(budget: ThumbnailMemoryBudget.dynamic().sharedBytes)
        let model = CacheSettingsModel(cache: cache, index: index, defaults: defaults, memory: memory)
        XCTAssertNil(model.draft.memoryGiB)
        model.memoryPressureChanged(.critical)
        XCTAssertEqual(model.dynamicMemoryGiB, 0.5)
        XCTAssertEqual(CacheSettingsModel.memoryLabel(model.dynamicMemoryGiB), "512 MiB")
        XCTAssertEqual(CacheSettingsModel.memoryLabel(1), "1 GiB")
        XCTAssertFalse(model.hasChanges)

        // The numeric manual value can equal the live dynamic amount and remain a distinct choice.
        model.draft.memoryGiB = 0.5
        XCTAssertTrue(model.hasChanges)
        XCTAssertNil(defaults.object(forKey: key))
        model.cancelChanges()
        XCTAssertNil(model.draft.memoryGiB)
        model.draft.memoryGiB = 0.5
        model.requestApply()
        XCTAssertTrue(spin { !model.busy })
        XCTAssertEqual(memory.budget, 320 * 1_048_576)
        let reopened = CacheSettingsModel(cache: cache, index: index, defaults: defaults, memory: memory)
        XCTAssertEqual(reopened.draft.memoryGiB, 0.5)
        reopened.memoryPressureChanged(.normal)
        XCTAssertEqual(reopened.dynamicMemoryGiB, ThumbnailMemoryBudget.dynamic().totalGiB)
        XCTAssertEqual(reopened.draft.memoryGiB, 0.5)
        XCTAssertFalse(reopened.hasChanges)

        reopened.draft.memoryGiB = 1
        reopened.memoryPressureChanged(.critical)
        XCTAssertEqual(reopened.draft.memoryGiB, 1)
        reopened.requestApply()
        XCTAssertTrue(spin { !reopened.busy })
        XCTAssertEqual(defaults.double(forKey: key), 1)
        XCTAssertEqual(memory.budget, ThumbnailMemoryBudget(totalGiB: 1).sharedBytes)
        reopened.draft.memoryGiB = nil
        reopened.requestApply()
        XCTAssertTrue(spin { !reopened.busy })
        XCTAssertNil(defaults.object(forKey: key))
        XCTAssertEqual(memory.budget, ThumbnailMemoryBudget.dynamic(pressure: .critical).sharedBytes)
        XCTAssertFalse(reopened.hasChanges)
    }

    @MainActor
    func testDeletingCacheWhileReadingResumesWallListAndDetail() throws {
        XCTAssertTrue(BrowserStorage.isTesting)
        guard BrowserStorage.isTesting else { return }
        let browser = BrowserController()
        let model = CacheSettingsModel()
        model.browser = browser
        browser.showWindow(nil)
        defer { browser.window?.orderOut(nil) }
        browser.open(library)
        XCTAssertTrue(spin { !browser.scanning && !browser.session.items.isEmpty })
        let index = try XCTUnwrap(browser.session.items.firstIndex(where: \.isPhoto))
        let photo = browser.session.items[index]
        browser.session.select(index: index)
        model.requestClearSubtree(library.path)
        model.confirm()
        XCTAssertTrue(browser.gridController.thumbnails.isPausedForTesting)
        browser.refreshUI()
        XCTAssertTrue(browser.gridController.thumbnails.isPausedForTesting)
        XCTAssertTrue(spin { !model.busy && browser.gridController.thumbnail(at: index) != nil })
        XCTAssertNil(model.errorMessage)
        browser.switchMode(.list)
        model.requestClearAll()
        model.confirm()
        XCTAssertTrue(spin { !model.busy && browser.listController.thumbnail(at: index) != nil })
        browser.activateItem(photo)
        model.requestClearAll()
        model.confirm()
        XCTAssertTrue(spin { !model.busy && browser.singleControllerForTesting.isShowing(photo) &&
            browser.pipeline.cachedPreview(index: index) != nil })
        XCTAssertTrue(browser.gridController.thumbnails.isPausedForTesting)
        XCTAssertTrue(browser.listController.thumbnails.isPausedForTesting)
        XCTAssertEqual(browser.deletionTargets, [photo.url])
        XCTAssertNil(model.errorMessage)
    }

    @MainActor
    func testHiddenInspectorReleasesPreviewAndCanShowTheSameFileAgain() throws {
        let browser = BrowserController()
        browser.showWindow(nil)
        defer { browser.window?.orderOut(nil) }
        browser.open(library)
        XCTAssertTrue(spin { !browser.scanning })
        let photo = try XCTUnwrap(browser.session.items.first(where: \.isPhoto))
        browser.activateItem(photo)
        XCTAssertTrue(spin { browser.canvas.displayedImage != nil })
        if browser.inspectorCollapsed { browser.toggleInspector() }
        XCTAssertTrue(spin { browser.inspector.hasPreviewImageForTesting && !browser.inspectorCollapsed })
        browser.toggleInspector()
        XCTAssertTrue(spin { browser.inspectorCollapsed && !browser.inspector.hasPreviewImageForTesting })
        browser.toggleInspector()
        XCTAssertTrue(spin { browser.inspector.hasPreviewImageForTesting })
    }

    @MainActor
    func testCacheDraftIsReversibleAndOnlyConfirmationDeletesDiskData() throws {
        let name = "CacheSettingsTest.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(8, forKey: ThumbnailMemoryStore.memoryBudgetKey)
        let cache = ThumbnailCache(root: root.appendingPathComponent("thumbs"))
        let index = DirectoryIndexCache(root: root.appendingPathComponent("listing"))
        let memory = ThumbnailMemoryStore(budget: ThumbnailMemoryBudget(totalGiB: 8).sharedBytes)
        let model = CacheSettingsModel(cache: cache, index: index, defaults: defaults, memory: memory)
        let file = library.appendingPathComponent("Photo1.jpg")
        let stamp = ThumbnailCache.stamp(of: file)
        let image = try PreviewDecoder.decode(url: file, maxPixelSize: 256)
        let original = try Data(contentsOf: file)
        memory.store(image, url: file, version: stamp, edge: 256)
        cache.store(.init(url: file, pixelSize: 256, image: image.image, stamp: stamp))
        cache.flush()
        index.store(try MediaEnumerator.scan(library), for: library)
        XCTAssertEqual(index.entryCount, 1)
        model.draft.diskGiB = 0
        model.draft.memoryGiB = 16
        model.requestApply()
        XCTAssertNotNil(model.confirmation)
        XCTAssertEqual(cache.entryCount, 1)
        XCTAssertEqual(model.applied.diskGiB, 2)
        XCTAssertEqual(defaults.integer(forKey: ThumbnailMemoryStore.memoryBudgetKey), 8)
        model.cancelConfirmation()
        model.cancelChanges()
        XCTAssertFalse(model.hasChanges)
        XCTAssertEqual(cache.entryCount, 1)
        XCTAssertEqual(index.entryCount, 1)
        model.draft.memoryGiB = 16
        model.draft.freshnessSeconds = 0
        model.requestApply()
        XCTAssertTrue(spin { !model.busy })
        XCTAssertEqual(memory.budget, ThumbnailMemoryBudget(totalGiB: 16).sharedBytes)
        XCTAssertEqual(CacheSettingsModel(cache: cache, index: index, defaults: defaults, memory: memory).draft.memoryGiB, 16)
        XCTAssertEqual(index.entryCount, 1, "改变目录清单复用策略不应清除清单")
        model.draft.diskGiB = 0
        model.requestApply()
        model.confirm()
        XCTAssertTrue(spin { !model.busy })
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.usage?.totalBytes, 0)
        XCTAssertEqual(index.entryCount, 0)
        XCTAssertEqual(cache.entryCount, 0)
        XCTAssertEqual(cache.currentByteLimit, 0)
        XCTAssertEqual(defaults.object(forKey: ThumbnailCache.limitDefaultsKey) as? Int, 0)
        XCTAssertNotNil(index.memorySnapshot(for: library))
        XCTAssertNotNil(memory.preview(url: file, version: stamp, edge: 256))
        XCTAssertEqual(try Data(contentsOf: file), original)
    }
}

/// 只检查按键匹配、焦点和菜单状态，不投递删除或剪贴板命令。
final class FileShortcutTests: WallTestCase {
    @MainActor
    func testOnlyInitialCommandBackspaceMatchesTrash() throws {
        func matches(_ code: UInt16, _ flags: NSEvent.ModifierFlags, repeated: Bool = false) throws -> Bool {
            let text = code == 51 ? "\u{7f}" : "\u{f728}"
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: 1, windowNumber: 0, context: nil, characters: text,
                charactersIgnoringModifiers: text, isARepeat: repeated, keyCode: code))
            return BrowserController.isTrashShortcut(event)
        }
        XCTAssertTrue(try matches(51, .command))
        XCTAssertFalse(try matches(51, .command, repeated: true))
        let otherFlags: [NSEvent.ModifierFlags] = [[], .shift, .option, .control, [.command, .option],
                                                   [.command, .shift], [.command, .function], [.command, .control]]
        for flags in otherFlags {
            XCTAssertFalse(try matches(51, flags))
            XCTAssertFalse(try matches(117, flags))
        }
        XCTAssertFalse(try matches(117, .command))
    }

    @MainActor
    func testFileMenuHasNoPermanentDeleteShortcutAndUsesStandardEditingKeys() throws {
        let browser = BrowserController()
        let previous = NSApp.windowsMenu
        defer { NSApp.windowsMenu = previous; browser.window?.orderOut(nil) }
        let menu = AppMenus.make(browser: browser)
        let items = menu.items.flatMap { $0.submenu?.items ?? [] }
        let shortcuts: [(Selector, String, NSEvent.ModifierFlags)] = [
            (#selector(BrowserController.moveFocusedSelectionToTrash), "\u{8}", .command),
            (#selector(BrowserController.undoFileOperation), "z", .command),
            (#selector(BrowserController.redoFileOperation), "z", [.command, .shift]),
            (#selector(BrowserController.cutFocusedSelection), "x", .command),
            (#selector(BrowserController.copyFocusedSelection), "c", .command),
            (#selector(BrowserController.pasteSelection), "v", .command),
            (#selector(BrowserController.moveFocusedPastedItems), "v", [.option, .command]),
            (#selector(BrowserController.selectAllItems), "a", .command)
        ]
        for (action, key, modifiers) in shortcuts {
            let item = try XCTUnwrap(items.first { $0.action == action })
            XCTAssertEqual(item.keyEquivalent, key)
            XCTAssertEqual(item.keyEquivalentModifierMask, modifiers)
            XCTAssertTrue(item.target === browser)
        }
        XCTAssertFalse(items.contains { $0.action == #selector(BrowserController.deletePermanently) })
        XCTAssertFalse(items.contains { $0.keyEquivalent == "\u{7f}" })
    }

    @MainActor
    func testFileShortcutsRequireCommittedContentFocus() throws {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        browser.open(library)
        XCTAssertTrue(spin { !browser.scanning && !browser.session.items.isEmpty })
        let trash = NSMenuItem(title: "", action: #selector(BrowserController.moveFocusedSelectionToTrash),
                               keyEquivalent: "\u{8}")
        XCTAssertFalse(browser.validateMenuItem(trash))
        let index = try XCTUnwrap(browser.session.items.firstIndex(where: \.isPhoto))
        browser.session.select(index: index)

        func pressBlank(in view: NSView, at point: NSPoint) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: view.convert(point, to: nil),
                modifierFlags: [], timestamp: 1, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1))
            view.mouseDown(with: event)
            XCTAssertFalse(browser.hasFileFocus)
            XCTAssertFalse(browser.validateMenuItem(trash))
        }

        let grid = browser.gridController.collection
        XCTAssertTrue(window.makeFirstResponder(grid))
        XCTAssertEqual(browser.validateMenuItem(trash), window.isKeyWindow)
        try pressBlank(in: grid, at: NSPoint(x: -10, y: -10))
        XCTAssertTrue(grid.isTrackingGesture)
        grid.cancelMarquee()
        XCTAssertEqual(browser.hasFileFocus, window.isKeyWindow)

        browser.switchMode(.list)
        window.layoutIfNeeded()
        let table = browser.listController.table
        XCTAssertTrue(window.makeFirstResponder(table))
        XCTAssertEqual(browser.validateMenuItem(trash), window.isKeyWindow)
        try pressBlank(in: table, at: NSPoint(x: 20, y: table.rect(ofRow: table.numberOfRows - 1).maxY + 10))
        XCTAssertTrue(table.isSelectingFromBlank)
        table.cancelBlankSelection()
        XCTAssertEqual(browser.session.selection, [index])

        browser.switchMode(.single)
        XCTAssertTrue(window.makeFirstResponder(browser.canvas))
        XCTAssertEqual(browser.validateMenuItem(trash), window.isKeyWindow)
        XCTAssertTrue(window.makeFirstResponder(nil))
        XCTAssertFalse(browser.validateMenuItem(trash))
    }

    @MainActor
    func testTextEditorAndOtherWindowNeverTargetBrowserFiles() throws {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        browser.open(library)
        XCTAssertTrue(spin { !browser.scanning && !browser.session.items.isEmpty })
        browser.session.selectFirst()
        let original = browser.session.selection
        let trash = NSMenuItem(title: "", action: #selector(BrowserController.moveFocusedSelectionToTrash),
                               keyEquivalent: "\u{8}")
        let move = NSMenuItem(title: "", action: #selector(BrowserController.moveFocusedPastedItems), keyEquivalent: "v")
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        editor.string = "Photo"
        window.contentView?.addSubview(editor)
        XCTAssertTrue(window.makeFirstResponder(editor))
        XCTAssertFalse(browser.hasFileFocus)
        XCTAssertFalse(browser.validateMenuItem(trash))
        XCTAssertFalse(browser.validateMenuItem(move))
        if window.isKeyWindow {
            XCTAssertTrue(browser.activeTextEditor === editor)
            browser.selectAllItems()
            XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: 5))
        }
        let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 140),
                             styleMask: [.titled], backing: .buffered, defer: false)
        other.makeKeyAndOrderFront(nil)
        defer { other.orderOut(nil) }
        XCTAssertFalse(browser.activeTextEditor === editor)
        XCTAssertTrue(window.makeFirstResponder(browser.gridController.collection))
        XCTAssertFalse(browser.hasFileFocus)
        XCTAssertFalse(browser.validateMenuItem(trash))
        browser.selectAllItems()
        XCTAssertEqual(browser.session.selection, original)
    }
}

extension BrowserInteractionTests {
    @MainActor
    func testCacheConfirmationWaitsForClickAndIgnoresStaleRequests() throws {
        let settings = SettingsWindowController()
        let cache = ThumbnailCache(root: root.appendingPathComponent("sheet-cache"), byteLimit: 5 * 1_073_741_824)
        let index = DirectoryIndexCache(root: root.appendingPathComponent("sheet-index"))
        let model = CacheSettingsModel(cache: cache, index: index)
        model.presentConfirmation = settings.model.presentConfirmation
        settings.model = model
        settings.show(selecting: .cache)
        let window = try XCTUnwrap(NSApp.windows.first { $0.delegate === settings })
        defer { window.close() }

        model.requestClearSubtree(library.path)
        let obsolete = try XCTUnwrap(model.confirmation?.id)
        XCTAssertNil(window.attachedSheet, "弹窗必须等按钮的点击处理结束")
        model.cancelConfirmation()
        model.requestClearAll()
        let fresh = try XCTUnwrap(model.confirmation?.id)
        XCTAssertNotEqual(obsolete, fresh)
        model.requestClearSubtree(library.path)
        XCTAssertEqual(model.confirmation?.id, fresh, "连点不能替换待确认的目标")
        XCTAssertTrue(spin { window.attachedSheet?.defaultButtonCell != nil })
        let alert = try XCTUnwrap(window.attachedSheet)
        XCTAssertEqual(alert.defaultButtonCell?.title, L("取消"))
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap { descendants($0) }
        }
        let buttons = descendants(try XCTUnwrap(alert.contentView)).compactMap { $0 as? NSButton }
        let action = try XCTUnwrap(buttons.first(where: { $0.hasDestructiveAction }))
        XCTAssertEqual(action.title, L("清空缓存"))
        XCTAssertTrue(action.keyEquivalent.isEmpty)
        window.endSheet(alert, returnCode: .alertFirstButtonReturn)
        XCTAssertTrue(spin { window.attachedSheet == nil && model.confirmation == nil })
        XCTAssertFalse(model.busy)
        model.draft.diskGiB = 0
        model.requestApply()
        XCTAssertNotNil(model.confirmation)
        window.close()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertNil(window.attachedSheet)
        XCTAssertNil(model.confirmation)
        XCTAssertEqual(cache.currentByteLimit, 5 * 1_073_741_824)
    }
}
