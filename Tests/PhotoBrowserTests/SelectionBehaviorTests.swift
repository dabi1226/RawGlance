import XCTest
import AppKit
@testable import PhotoBrowser
@testable import PhotoBrowserCore

final class SelectionBehaviorTests: WallTestCase {
    @MainActor
    func testLargeSelectionIsCompleteAfterScrollAccessibilityDragDetailAndReplacement() throws {
        let folder = root.appendingPathComponent("bulk", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let photo = try writeJPEG(folder.appendingPathComponent("0.jpg"), width: 160, height: 120)
        for i in 1...4500 { try Data([1]).write(to: folder.appendingPathComponent("\(i).txt", isDirectory: false)) }
        let b = BrowserController()
        let w = try XCTUnwrap(b.window)
        w.orderBack(nil)
        defer { w.orderOut(nil) }
        b.open(folder)
        let s = b.session, grid = b.gridController, view = grid.collection
        XCTAssertTrue(spin { !s.isLoading && s.items.count == 4501 })
        w.layoutIfNeeded()
        s.selectAll()
        XCTAssertEqual(view.selectionIndexes, s.selection)
        XCTAssertEqual(view.selectionIndexPaths.count, s.items.count)
        XCTAssertEqual(s.selectedItems, s.items)
        let groupKeys = IndexSet(integersIn: 5..<4400)
        s.setSelection(groupKeys)
        w.makeFirstResponder(view)
        let extend = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [.shift, .function, .numericPad], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: w.windowNumber, context: nil, characters: "\u{f700}", charactersIgnoringModifiers: "\u{f700}",
            isARepeat: false, keyCode: 126))
        view.keyDown(with: extend)
        XCTAssertTrue(groupKeys.isSubset(of: s.selection))
        XCTAssertEqual(view.selectionIndexes, s.selection)
        s.selectAll()
        grid.scrollToOffsetForTesting(12_000)
        w.layoutIfNeeded()
        let visible = grid.visibleIndexes
        XCTAssertGreaterThan(visible.first ?? 0, 0)
        let index = try XCTUnwrap(visible.first)
        let cell = try XCTUnwrap(view.item(at: IndexPath(item: index, section: 0)))
        XCTAssertTrue(cell.view.isAccessibilitySelected())
        cell.view.setAccessibilitySelected(false)
        XCTAssertFalse(cell.isSelected)
        XCTAssertFalse(s.selection.contains(index))
        let dragged = try XCTUnwrap(view.dragItems?(visible.last!, .zero))
        XCTAssertEqual(dragged.originals, s.selectedItems)
        XCTAssertFalse(dragged.originals.contains(s.items[index]))
        let group = s.selection
        let open = try XCTUnwrap(s.items.first { $0.url == photo })
        b.activateItem(open)
        XCTAssertEqual(b.deletionTargets, [photo])
        b.goBack()
        XCTAssertEqual(s.selection, group)
        XCTAssertEqual(view.selectionIndexes, group)
        b.activateItem(open)
        let replaced = s.items[1000].url
        try Data([2]).write(to: replaced, options: .atomic)
        s.reloadFromDisk()
        XCTAssertTrue(spin { !s.isLoading })
        b.goBack()
        XCTAssertEqual(s.selection, group.subtracting([1000]))
        XCTAssertFalse(b.deletionTargets.contains(replaced))
        s.clearSelection()
        XCTAssertTrue(view.selectionIndexes.isEmpty)
        XCTAssertTrue(view.visibleItems().allSatisfy { !$0.isSelected })
    }

    func testQuickLookKeepsTheViewedMemberThroughRefreshResortAndRemoval() throws {
        let session = BrowserSession()
        session.load(library)
        XCTAssertTrue(spin { !session.isLoading })
        let originals = Array(session.items.filter(\.isPhoto).prefix(5))
        session.setSelection(IndexSet([0, 2, 4].compactMap { session.index(of: originals[$0].url) }))
        var preview = QuickLookSelection()
        XCTAssertEqual(preview.update(from: session, currentIndex: -1), .reload(0))
        XCTAssertEqual(preview.count, 3)
        XCTAssertNil(preview.url(at: -1))
        XCTAssertNil(preview.url(at: 3))
        XCTAssertEqual(preview.url(at: 2), originals[4].url)
        XCTAssertEqual(preview.update(from: session, currentIndex: 2), .unchanged)
        session.setSort(key: .name, ascending: false)
        XCTAssertEqual(preview.update(from: session, currentIndex: 2), .reload(0))
        XCTAssertEqual(preview.url(at: 0), originals[4].url)
        session.forget([originals[2].url])
        XCTAssertEqual(preview.update(from: session, currentIndex: 0), .reload(0))
        XCTAssertEqual(preview.count, 2)
        XCTAssertNil(preview.url(at: 2))
        XCTAssertEqual(preview.url(at: 0), originals[4].url)
        session.select(originals[0].url)
        XCTAssertEqual(preview.update(from: session, currentIndex: 1), .reload(try XCTUnwrap(session.selection.first)))
        XCTAssertEqual(preview.count, session.items.count)
        session.select(originals[1].url)
        let newRow = try XCTUnwrap(session.selection.first)
        XCTAssertEqual(preview.update(from: session, currentIndex: 0), .select(newRow))
        XCTAssertEqual(preview.url(at: newRow), originals[1].url)
        session.clearSelection()
        XCTAssertEqual(preview.update(from: session, currentIndex: newRow), .close)
        XCTAssertNil(preview.url(at: newRow))
        XCTAssertEqual(preview.count, 0)
    }

    @MainActor
    func testGridAccessibilityNamesSelectionAndPressSurviveHiddenCaptions() throws {
        let browser = BrowserController()
        browser.showWindow(nil)
        let window = try XCTUnwrap(browser.window)
        defer { window.orderOut(nil) }
        browser.open(library)
        XCTAssertTrue(spin { !browser.scanning && !browser.session.items.isEmpty })
        let grid = browser.gridController
        grid.setShowsFilenames(false)
        window.layoutIfNeeded()
        let session = browser.session
        let photos = Array(session.items.indices.filter { session.items[$0].isPhoto }.prefix(2))
        let first = try XCTUnwrap(photos.first), last = try XCTUnwrap(photos.last)
        let firstCell = try XCTUnwrap(grid.collection.item(at: IndexPath(item: first, section: 0)))
        let secondCell = try XCTUnwrap(grid.collection.item(at: IndexPath(item: last, section: 0)))
        let folder = try XCTUnwrap(grid.collection.item(at: IndexPath(item: 0, section: 0)))
        XCTAssertTrue(firstCell.view.isAccessibilityElement())
        XCTAssertEqual(firstCell.view.accessibilityLabel(), session.items[first].name)
        XCTAssertEqual(firstCell.view.accessibilityRoleDescription(), MediaKind.image.localizedName)
        XCTAssertEqual(folder.view.accessibilityRoleDescription(), L("文件夹"))
        firstCell.view.setAccessibilitySelected(true)
        secondCell.view.setAccessibilitySelected(true)
        XCTAssertTrue(firstCell.view.isAccessibilitySelected())
        XCTAssertEqual(session.selection, IndexSet(photos))
        secondCell.view.setAccessibilitySelected(false)
        XCTAssertEqual(session.selection, [first])
        XCTAssertFalse(secondCell.view.isAccessibilitySelected())
        let opened = session.items[last]
        XCTAssertTrue(secondCell.view.accessibilityPerformPress())
        XCTAssertTrue(browser.singleControllerIsVisible)
        XCTAssertEqual(browser.deletionTargets, [opened.url])
        XCTAssertFalse(firstCell.view.accessibilityPerformPress(), "大图下面的旧格子不应响应操作")
        browser.goBack()
        browser.switchMode(.list)
        XCTAssertFalse(secondCell.view.accessibilityPerformPress())
        XCTAssertEqual(session.currentURL, opened.url)
    }

    func testReplacingASelectedFileWithANamesakeDoesNotTransferTheDeletionTarget() throws {
        let b = BrowserController()
        b.showWindow(nil)
        defer { b.window?.orderOut(nil) }
        b.open(library)
        let session = b.session
        XCTAssertTrue(spin { !session.isLoading })
        let photos = session.items.filter(\.isPhoto)
        let a = photos[0], bSide = photos[1], kept = photos[2]
        session.select(a.url)
        let data = try Data(contentsOf: a.url)
        try data.write(to: a.url, options: .atomic)
        try fm.setAttributes([.modificationDate: a.modified], ofItemAtPath: a.url.path)
        b.reloadFolder()
        XCTAssertTrue(spin { !session.isLoading })
        let replacement = try XCTUnwrap(session.items.first { $0.url == a.url })
        XCTAssertNotEqual(replacement.fileID, a.fileID)
        XCTAssertTrue(b.deletionTargets.isEmpty)

        session.setSelection(IndexSet([try XCTUnwrap(session.index(of: bSide.url)),
                                       try XCTUnwrap(session.index(of: kept.url))]))
        b.activateItem(kept)
        try fm.removeItem(at: bSide.url)
        try fm.createDirectory(at: bSide.url, withIntermediateDirectories: false)
        b.reloadFolder()
        XCTAssertTrue(spin { !session.isLoading })
        b.goBack()
        XCTAssertEqual(b.deletionTargets, [kept.url], "同名目录不能成为用户之前选中的照片")
    }

    func testSelectionSnapshotWithNoFileIDRequiresMatchingVersion() throws {
        let url = library.appendingPathComponent("sample.nef")
        let date = Date()
        func item(_ size: Int64) -> MediaItem {
            .init(url: url, name: url.lastPathComponent, kind: .raw, isDirectory: false, size: size,
                  modified: date, created: date, fileID: 0)
        }
        let selected = BrowserSession.SelectionSnapshot([item(10)])
        XCTAssertEqual(selected.matches(in: [item(10)]), [0])
        XCTAssertTrue(selected.matches(in: [item(20)]).isEmpty)
    }

    func testRemovalTracksHiddenRowsAndCountsWithoutLosingNamesakesInOtherFolders() throws {
        let session = BrowserSession()
        session.load(library)
        XCTAssertTrue(spin { !session.isLoading })
        session.setSort(key: .name, ascending: false)
        let original = session.items
        let jpeg = try XCTUnwrap(original.first { $0.name == "Photo2.JPEG" })
        let first = try XCTUnwrap(original.first { $0.name == "Photo10.jpg" })
        let last = try XCTUnwrap(original.first { $0.name == "Photo1.jpg" })
        let folder = try XCTUnwrap(original.first(where: \.isDirectory))
        session.selectedExtensions = ["jpg"]
        session.select(first.url)
        let oldRevision = session.listingRevision
        session.forget([root.appendingPathComponent(first.name)])
        XCTAssertEqual(session.listingRevision, oldRevision)
        XCTAssertEqual(session.currentURL, first.url)
        session.forget([jpeg.url, last.url, folder.url, root.appendingPathComponent(first.name)])
        XCTAssertEqual(session.currentURL, first.url)
        XCTAssertEqual(session.totalUnfilteredCount, original.count - 3)
        XCTAssertEqual(session.availableExtensions.map(\.suffix), ["jpg", "txt"])
        XCTAssertEqual(session.availableExtensions.map(\.count), [10, 1])
        session.selectedExtensions = []
        let gone = Set([jpeg.url, last.url, folder.url])
        XCTAssertEqual(session.items, original.filter { !gone.contains($0.url) })
        session.selectedExtensions = ["txt"]
        XCTAssertEqual(session.items.map(\.name), ["ignored.txt"])
        session.forget([first.url])
        session.selectedExtensions = []
        XCTAssertFalse(session.items.contains(first))
        XCTAssertEqual(session.availableExtensions.first?.count, 9)
    }

    func testRemovalRespectsRemainingSelectionAndStopsAtTheLastPhoto() throws {
        let session = BrowserSession()
        session.load(library)
        XCTAssertTrue(spin { !session.isLoading })
        let photos = session.items.filter(\.isPhoto).map(\.url)
        let last = try XCTUnwrap(photos.last)
        session.select(last)
        session.forget([last])
        XCTAssertEqual(session.currentURL, photos.dropLast().last)
        session.setSelection(IndexSet(session.items.indices.filter { session.items[$0].isPhoto }))
        session.forget(Array(photos.dropFirst().dropLast()))
        XCTAssertEqual(session.selectedItems.map(\.url), [photos[0]])
        session.forget([photos[0]])
        XCTAssertTrue(session.selection.isEmpty)
        XCTAssertFalse(session.items.isEmpty)
        session.select(index: 0)
        XCTAssertTrue(try XCTUnwrap(session.current).isDirectory)
        session.forget([try XCTUnwrap(session.currentURL)])
        XCTAssertTrue(session.selection.isEmpty)
    }

    func testOpeningMixedAndFolderOnlyDirectoriesNeverTargetsAnItem() throws {
        let onlyFolders = root.appendingPathComponent("Folders", isDirectory: true)
        for name in ["#recycle", "2024", "2025", "2026"] {
            try fm.createDirectory(at: onlyFolders.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let browser = BrowserController()
        browser.showWindow(nil)
        defer { browser.window?.orderOut(nil) }
        let session = browser.session
        for mode in [ViewMode.list, .grid] {
            browser.switchMode(mode)
            for directory in [library!, onlyFolders, library!, onlyFolders] {
                browser.open(directory)
                XCTAssertTrue(spin { !browser.scanning && !session.items.isEmpty })
                browser.window?.layoutIfNeeded()
                XCTAssertNil(session.current)
                XCTAssertTrue(session.selection.isEmpty)
                XCTAssertTrue(browser.deletionTargets.isEmpty)
                XCTAssertTrue(browser.selectionLabelText.isEmpty)
                if mode == .list {
                    XCTAssertEqual(browser.listController.table.selectedRow, -1)
                } else {
                    XCTAssertTrue(browser.gridController.collection.selectionIndexPaths.isEmpty)
                }
                session.select(index: 0)
                XCTAssertEqual(browser.deletionTargets, [session.items[0].url])
            }
        }
    }

    func testFiltersRefreshAndTypedNavigationRespectExplicitDeselection() throws {
        let session = BrowserSession()
        session.load(library)
        XCTAssertTrue(spin { !session.isLoading })
        XCTAssertFalse(session.items.isEmpty)
        session.selectFirst()
        let name = try XCTUnwrap(session.current?.name)
        session.ascending.toggle()
        session.refresh(trustingCache: false, forceRescan: true)
        XCTAssertTrue(spin { !session.isLoading })
        XCTAssertEqual(session.current?.name, name)
        session.searchText = "Photo11.jpg"
        XCTAssertFalse(session.items.isEmpty)
        XCTAssertTrue(session.selection.isEmpty)
        session.searchText = ""
        session.selectFirst()
        session.clearSelection()
        session.selectedExtensions = ["jpg"]
        session.selectedExtensions = []
        session.refresh(trustingCache: false, forceRescan: true)
        XCTAssertTrue(spin { !session.isLoading })
        XCTAssertTrue(session.selection.isEmpty)
        session.selectFirst()
        var done = false
        session.loadAddress(root) { result in
            if case .failure(let error) = result { XCTFail(String(describing: error)) }
            done = true
        }
        XCTAssertTrue(spin { done })
        XCTAssertEqual(session.directory?.path, root.path)
        XCTAssertFalse(session.items.isEmpty)
        XCTAssertTrue(session.selection.isEmpty)
        session.forget([try XCTUnwrap(session.items.first?.url)])
        XCTAssertTrue(session.selection.isEmpty)
    }

    @MainActor
    func testListDoubleClickRestoresOnlyTheOriginalGroupForThatRow() throws {
        let browser = BrowserController()
        browser.showWindow(nil)
        defer { browser.window?.orderOut(nil) }
        browser.switchMode(.list)
        browser.open(library)
        XCTAssertTrue(spin { !browser.scanning })
        let list = browser.listController, session = browser.session
        let group = IndexSet(session.items.indices.filter { session.items[$0].isPhoto }.prefix(3))
        let row = try XCTUnwrap(group.last)
        session.setSelection(group)
        list.table.trackClick(row: row, count: 1, modifiers: [])
        session.select(index: row)
        list.table.trackClick(row: row, count: 2, modifiers: [])
        list.openItem(at: row, restoring: list.table.groupForDoubleClick(at: row))
        XCTAssertEqual(browser.deletionTargets, [session.items[row].url])
        browser.goBack()
        XCTAssertEqual(session.selection, group)
        list.table.trackClick(row: row, count: 1, modifiers: [])
        list.table.trackClick(row: row - 1, count: 2, modifiers: [])
        XCTAssertNil(list.table.groupForDoubleClick(at: row - 1))
        list.table.trackClick(row: row, count: 1, modifiers: [])
        list.table.cancelRowPress()
        list.table.trackClick(row: row, count: 2, modifiers: [])
        XCTAssertNil(list.table.groupForDoubleClick(at: row))
    }

    func testCommandDeselectKeepsNearbyAnchorForShiftSelection() throws {
        let browser = BrowserController()
        browser.showWindow(nil)
        defer { browser.window?.orderOut(nil) }
        browser.open(library)
        XCTAssertTrue(spin { !browser.scanning })
        let wall = browser.gridController.collection
        _ = wall.onClick?(1, [])
        _ = wall.onClick?(8, .command)
        _ = wall.onClick?(10, .command)
        _ = wall.onClick?(10, .command)
        XCTAssertEqual(browser.session.selection, [1, 8])
        _ = wall.onClick?(11, .shift)
        XCTAssertEqual(browser.session.selection, IndexSet(integersIn: 8...11))
    }

    func testCompleteDoubleClickOnSelectedTileRestoresGroupButSingleClickCommitsImmediately() throws {
        let b = BrowserController()
        let window = try XCTUnwrap(b.window)
        b.showWindow(nil)
        defer { window.orderOut(nil) }
        b.open(library)
        XCTAssertTrue(spin { !b.scanning })
        let grid = b.gridController, collection = grid.collection
        let group = IndexSet(b.session.items.indices.filter { b.session.items[$0].isPhoto }.prefix(3))
        let clicked = try XCTUnwrap(group.last)
        let original = group.map { b.session.items[$0].url }
        b.session.setSelection(group)
        window.layoutIfNeeded()
        XCTAssertTrue(spin { grid.thumbnail(at: clicked) != nil })
        let photo = try XCTUnwrap(grid.transitionSource(at: clicked, in: collection))
        let location = collection.convert(CGPoint(x: photo.frame.midX, y: photo.frame.midY), to: nil)
        func mouse(_ type: NSEvent.EventType, clicks: Int) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: clicks, clickCount: clicks, pressure: 1))
            if type == .leftMouseDown { collection.mouseDown(with: event) }
            else { collection.mouseUp(with: event) }
        }
        try mouse(.leftMouseDown, clicks: 1)
        XCTAssertEqual(b.session.selection, group)
        try mouse(.leftMouseUp, clicks: 1)
        XCTAssertEqual(b.deletionTargets, [original[2]])
        try mouse(.leftMouseDown, clicks: 2)
        try mouse(.leftMouseUp, clicks: 2)
        XCTAssertTrue(b.singleControllerIsVisible)
        XCTAssertEqual(b.deletionTargets, [original[2]])
        b.step(1)
        b.goBack()
        XCTAssertEqual(b.deletionTargets, original)
        // A single click followed by Space must not consume the saved double-click selection.
        try mouse(.leftMouseDown, clicks: 1)
        try mouse(.leftMouseUp, clicks: 1)
        b.openSelection()
        b.step(1)
        let visited = try XCTUnwrap(b.session.currentURL)
        b.goBack()
        XCTAssertEqual(b.deletionTargets, [visited])
    }

    @MainActor
    func testRepeatedPhotoDragsUseTheSameTileAndNeverBecomeMarquee() throws {
        let browser = BrowserController()
        browser.showWindow(nil)
        let window = try XCTUnwrap(browser.window)
        defer { window.orderOut(nil) }
        browser.open(library)
        let wall = browser.gridController
        let collection = wall.collection
        XCTAssertTrue(spin { !browser.scanning && browser.files.count > 2 })
        window.makeKeyAndOrderFront(nil)
        window.layoutIfNeeded()
        let index = try XCTUnwrap(browser.session.items.firstIndex { $0.isPhoto })
        let path = IndexPath(item: index, section: 0)
        XCTAssertTrue(spin { wall.transitionSource(at: index, in: collection) != nil })
        let cell = try XCTUnwrap(collection.item(at: path) as? MediaGridItem)
        let frame = cell.photoFrameInCollection
        let point = NSPoint(x: frame.midX, y: frame.midY)
        let target = NSPoint(x: point.x + frame.width * 1.2, y: point.y + 41)
        let origin = collection.visibleRect.origin
        func send(_ type: NSEvent.EventType, _ location: NSPoint, clicks: Int = 1) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: collection.convert(location, to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: clicks, pressure: 1))
            switch type {
            case .leftMouseDown: collection.mouseDown(with: event)
            case .leftMouseDragged: collection.mouseDragged(with: event)
            default: collection.mouseUp(with: event)
            }
        }
        var captured: [[String]] = []
        collection.startFileDrag = { view, items, _, source in
            XCTAssertFalse(source === view, "The file drag must not use collection reordering")
            XCTAssertEqual((source as? MediaDragOrigin)?.draggedMedia, browser.session.selectedItems)
            captured.append(items.compactMap { ($0.item as? NSPasteboardItem)?.string(forType: .fileURL) })
        }
        let url = browser.files[index]
        for pass in 1...3 {
            XCTAssertEqual(collection.photoHitTest?(point), index)
            try send(.leftMouseDown, point)
            try send(.leftMouseDragged, target)
            // A drag session can consume the release without forwarding it to the document.
            if pass != 1 { try send(.leftMouseUp, target) }
            XCTAssertEqual(captured.count, pass)
            XCTAssertEqual(captured.last, [url.absoluteString])
            XCTAssertEqual(browser.session.selection, IndexSet(integer: index))
            XCTAssertFalse(cell.view.isHidden)
            XCTAssertEqual(cell.view.alphaValue, 1)
            XCTAssertTrue(collection.item(at: path) === cell)
            XCTAssertEqual(cell.photoFrameInCollection, frame)
            XCTAssertEqual(collection.visibleRect.origin, origin)
            XCTAssertNil(cell.marqueeSelected)
        }
        let group = IndexSet([index, index + 1])
        browser.session.setSelection(group)
        try send(.leftMouseDown, point)
        try send(.leftMouseDragged, target)
        try send(.leftMouseUp, target)
        XCTAssertEqual(captured.last, group.map { browser.files[$0].absoluteString })
        XCTAssertEqual(browser.session.selection, group)
        try send(.leftMouseDown, point)
        try send(.leftMouseUp, point)
        XCTAssertEqual(browser.session.selection, IndexSet(integer: index))
    }
}

private final class PressSample: NSEvent {
    var kind: EventType = .leftMouseDown
    var point = NSPoint.zero
    var pressureStage = 1
    var clicks = 1
    var mask: EventTypeMask = .pressure
    override var type: EventType { kind }
    override var clickCount: Int { clicks }
    override var locationInWindow: NSPoint { point }
    override var associatedEventsMask: EventTypeMask { mask }
    override var modifierFlags: ModifierFlags { [] }
    override var stage: Int { pressureStage }
}

final class QuickLookGestureTests: WallTestCase {
    @MainActor
    private func openGrid() throws -> BrowserController {
        let b = BrowserController()
        let w = try XCTUnwrap(b.window)
        w.setFrame(CGRect(x: 60, y: 40, width: 1100, height: 680), display: false)
        w.makeKeyAndOrderFront(nil)
        b.open(library)
        XCTAssertTrue(spin { !b.scanning && b.gridController.thumbnail(at: 4) != nil })
        w.layoutIfNeeded()
        return b
    }

    @MainActor
    func testForcePressKeepsGroupOnMouseUpStartsAtHitAndDoesNotRepeat() throws {
        let b = try openGrid()
        let w = try XCTUnwrap(b.window)
        defer { w.orderOut(nil) }
        let cv = b.gridController.collection
        let group: IndexSet = [2,3,5]
        b.session.setSelection(group)
        var hits: [Int] = []
        b.previewAtPoint = { _, row in hits.append(row) }
        for row in [3,4] {
            let frame = try XCTUnwrap(b.gridController.transitionSource(at: row, in: cv)).frame
            let p = PressSample()
            p.point = cv.convert(CGPoint(x: frame.midX, y: frame.midY), to: nil)
            XCTAssertFalse(b.routeInput(p))
            cv.mouseDown(with: p)
            XCTAssertTrue(cv.isTrackingGesture)
            p.kind = .pressure
            XCTAssertFalse(b.routeInput(p))
            p.pressureStage = 2
            XCTAssertTrue(b.routeInput(p))
            XCTAssertTrue(b.routeInput(p))
            w.quickLook(with: p)
            p.kind = .leftMouseUp
            XCTAssertFalse(b.routeInput(p))
            cv.mouseUp(with: p)
            XCTAssertEqual(b.session.selection, group)
            XCTAssertFalse(cv.isTrackingGesture)
            XCTAssertEqual(hits, row == 3 ? [3] : [3,4])
            var q = QuickLookSelection()
            let position = row == 3 ? 1 : 0
            XCTAssertEqual(q.update(from: b.session, currentIndex: -1, startingAt: row), .reload(position))
            XCTAssertEqual(q.count, row == 3 ? 3 : 1)
            XCTAssertEqual(q.url(at: position), b.session.item(at: row)?.url)
            XCTAssertEqual(q.update(from: b.session, currentIndex: position), .unchanged)
        }
    }

    @MainActor
    func testSystemLookupTargetsListAndDetailButRejectsDragsDoubleClicksAndReplacements() throws {
        let b = try openGrid()
        let w = try XCTUnwrap(b.window)
        defer { w.orderOut(nil) }
        b.switchMode(.list)
        w.layoutIfNeeded()
        let table = b.listController.table
        let p = PressSample()
        var hits: [Int] = []
        b.previewAtPoint = { _, row in hits.append(row) }
        p.point = table.convert(CGPoint(x: 80, y: table.rect(ofRow: 3).midY), to: nil)
        b.session.setSelection([2,3,4])
        w.quickLook(with: p)
        XCTAssertEqual(hits, [3])
        XCTAssertEqual(b.session.selection, [2,3,4])
        for interaction in 0...3 {
            p.kind = .leftMouseDown
            p.pressureStage = 1
            p.clicks = interaction == 0 ? 2 : 1
            p.mask = interaction == 1 ? [] : .pressure
            XCTAssertFalse(b.routeInput(p))
            if interaction == 2 {
                p.kind = .leftMouseDragged
                p.point.x += 8
                XCTAssertFalse(b.routeInput(p))
            } else if interaction == 3 {
                b.session.setSort(key: .name, ascending: false)
            }
            p.kind = .pressure
            p.pressureStage = 2
            XCTAssertFalse(b.routeInput(p))
        }
        XCTAssertEqual(hits, [3])
        b.session.selectFirst()
        b.openSelection()
        XCTAssertTrue(spin { b.canvas.displayedImage != nil && b.detailTransitionForTesting == nil })
        let row = b.index
        p.kind = .leftMouseDown
        p.point = b.canvas.convert(CGPoint(x: b.canvas.bounds.midX, y: b.canvas.bounds.midY), to: nil)
        XCTAssertFalse(b.routeInput(p))
        b.canvas.mouseDown(with: p)
        p.kind = .pressure
        XCTAssertTrue(b.routeInput(p))
        XCTAssertEqual(hits, [3,row])
        XCTAssertTrue(b.singleControllerIsVisible)
        XCTAssertEqual(b.index, row)
    }
}
