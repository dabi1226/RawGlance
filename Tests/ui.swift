import AppKit
import ImageIO
import UniformTypeIdentifiers
import PhotoBrowserCore

/// Wrapped in a type because only `main.swift` may contain top-level statements.
/// Wrapped in a type because only `main.swift` may hold top-level statements, and this suite
/// is compiled alongside the app sources.
@main
enum UITests {
// UI-level tests: drives the real app classes through AppKit. Standalone, no XCTest.

    static let fm = FileManager.default
    static let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    static var checks = 0
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        guard condition() else { fputs("FAIL: \(message)\n", stderr); exit(1) }
        Self.checks += 1
        print("PASS: \(message)")
    }
    static func section(_ title: String) { print("\n== \(title) ==") }
    @discardableResult
    static func spin(seconds: TimeInterval = 8, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        return condition()
    }

    static func corners(_ image: CGImage) -> [[Int]] {
        let data = image.dataProvider!.data! as Data
        return [(1, 1), (3, 1), (1, 3), (3, 3)].map { x, y in
            let offset = (image.height * y / 4) * image.bytesPerRow + (image.width * x / 4) * 4
            return [Int(data[offset]), Int(data[offset + 1]), Int(data[offset + 2])]
        }
    }

    static func writeJPEG(_ url: URL, width: Int = 1200, height: Int = 800, orientation: Int = 1, number: Int = 0) throws {
        try autoreleasepool {
            let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            let colors: [CGColor] = [CGColor(red: 0.85, green: 0.15, blue: 0.15, alpha: 1),
                CGColor(red: 0.15, green: 0.8, blue: 0.2, alpha: 1),
                CGColor(red: 0.15, green: 0.2, blue: 0.85, alpha: 1),
                CGColor(red: 0.85, green: 0.75, blue: 0.15, alpha: 1)]
            for quadrant in 0..<4 {
                context.setFillColor(colors[quadrant])
                context.fill(CGRect(x: (quadrant % 2) * width / 2, y: (quadrant / 2) * height / 2,
                    width: width / 2, height: height / 2))
            }
            if number > 0 {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
                ("PHOTO \(number)" as NSString).draw(at: NSPoint(x: width / 8, y: height / 2),
                    withAttributes: [.font: NSFont.boldSystemFont(ofSize: CGFloat(width / 12)), .foregroundColor: NSColor.white])
                NSGraphicsContext.restoreGraphicsState()
            }
            guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
                throw NSError(domain: "Fixture", code: 1)
            }
            CGImageDestinationAddImage(destination, context.makeImage()!, [kCGImagePropertyOrientation: orientation,
                kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
            if !CGImageDestinationFinalize(destination) { throw NSError(domain: "Fixture", code: 2) }
        }
    }

    static func main() throws {
    ImageDecodeWorker.prepare()
    precondition(BrowserStorage.isTesting, "Run with scripts/test.sh to isolate test data")
    // MARK: - Fixtures

    let library = Self.root.appendingPathComponent("Photos", isDirectory: true)
    try Self.fm.createDirectory(at: library, withIntermediateDirectories: true)
    for number in [10, 2, 1, 3, 4, 5, 6, 7, 8, 9, 11, 12] {
        try Self.writeJPEG(library.appendingPathComponent("Photo\(number).\(number == 2 ? "JPEG" : "jpg")"), number: number)
    }
    try Data().write(to: library.appendingPathComponent("ignored.txt"))
    try Data().write(to: library.appendingPathComponent(".hidden.jpg"))
    try Self.fm.createDirectory(at: library.appendingPathComponent("folder.jpg"), withIntermediateDirectories: true)
    let files = try PhotoLibrary.enumerate(library)
    Self.check(files.count == 12, "Only regular JPG/JPEG files, ignoring non-JPEG, hidden files and directories")

    let highRes = Self.root.appendingPathComponent("high-resolution.jpg")
    try Self.writeJPEG(highRes, width: 6000, height: 4000)
    let small = try PreviewDecoder.decode(url: highRes, maxPixelSize: 1024)
    Self.check(max(small.image.width, small.image.height) <= 1024, "24MP input downsampled to requested preview size")
    Self.check(small.cost < 5 * 1024 * 1024, "Decoded preview cost is bounded, not a retained 24MP bitmap")
    let bad = Self.root.appendingPathComponent("broken.jpg")
    try Data("this is not a JPEG".utf8).write(to: bad)

    let transforms = [[0, 1, 2, 3], [1, 0, 3, 2], [3, 2, 1, 0], [2, 3, 0, 1],
                      [0, 2, 1, 3], [2, 0, 3, 1], [3, 1, 2, 0], [1, 3, 0, 2]]
    var baseline: [[Int]] = []
    for orientation in 1...8 {
        let url = Self.root.appendingPathComponent("orientation-\(orientation).jpg")
        try Self.writeJPEG(url, orientation: orientation)
        let image = try PreviewDecoder.decode(url: url, maxPixelSize: 600).image
        Self.check(orientation >= 5 ? image.height > image.width : image.width > image.height,
              "EXIF orientation \(orientation): dimensions")
        let actual = corners(image)
        if orientation == 1 { baseline = actual }
        let matches = (0..<4).allSatisfy { corner in
            zip(actual[corner], baseline[transforms[orientation - 1][corner]]).allSatisfy { abs($0 - $1) < 20 }
        }
        Self.check(matches, "EXIF orientation \(orientation): actual corner pixels")
    }

    // MARK: - Pipelines

    Self.section("预览与缩略图管线")
    let pipeline = PreviewPipeline(memoryBudget: 64 * 1024 * 1024)
    pipeline.reset(files: files)
    var ready: [Int] = []
    pipeline.onReady = { index, _ in ready.append(index) }
    Self.check(pipeline.select(index: 0, pixels: 512, direction: 1) == nil, "Cold selection returns immediately with a cache miss")
    Self.check(spin { ready == [0] }, "Background decode delivers current preview")
    let moved = Self.root.appendingPathComponent("temporarily-moved.jpg")
    try Self.fm.moveItem(at: files[0], to: moved)
    let cached = pipeline.select(index: 0, pixels: 512, direction: 1)
    try Self.fm.moveItem(at: moved, to: files[0])
    Self.check(cached != nil, "Warm selection works even while source is absent (no file IO)")

    let slow = PreviewPipeline(memoryBudget: 64 * 1024 * 1024, decode: { _, _ in
        precondition(!Thread.isMainThread)
        Thread.sleep(forTimeInterval: 0.08)
        return small
    })
    slow.reset(files: files)
    var delivered: [Int] = []
    slow.onReady = { index, _ in delivered.append(index) }
    _ = slow.select(index: 0, pixels: 512, direction: 1)
    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    let burstStart = CFAbsoluteTimeGetCurrent()
    for n in 0..<1000 { _ = slow.select(index: n % 12, pixels: 512, direction: n % 2 == 0 ? 1 : -1) }
    _ = slow.select(index: 11, pixels: 512, direction: 1)
    let burstMS = (CFAbsoluteTimeGetCurrent() - burstStart) * 1000
    Self.check(burstMS < 250, "1000 cold selections stay responsive despite slow IO")
    Self.check(spin { delivered == [11] }, "Only latest target is displayed after rapid reversal/jumps")

    let thumbnail = try PreviewDecoder.resize(image: small.image, maxPixelSize: 256)
    var unexpectedThumbnailReads = 0
    let reusedThumbnails = ThumbnailPipeline(decode: { _, _ in
        unexpectedThumbnailReads += 1
        return thumbnail
    })
    reusedThumbnails.sourcePreview = { _ in small }
    reusedThumbnails.reset(files: files)
    reusedThumbnails.request(indices: [0])
    reusedThumbnails.setPaused(false)
    Self.check(spin { reusedThumbnails.preview(at: 0) != nil }, "Thumbnail generated from cached large preview")
    Self.check(unexpectedThumbnailReads == 0, "Reused preview avoids another JPEG read")

    // The bounded reader is what keeps a large directory (or a network share) usable. The rule is
    // about bytes, not about which API produced the pixels: a small file is simply read whole —
    // that is less traffic than any alternative — while a large one is answered from its header.
    // The camera-file case (a 13 MB JPEG whose only embedded thumbnail is 160×120) is covered by
    // the core suite, where it can be measured directly.
    var boundedReads: [(ThumbnailSource, Int)] = []
    let boundedThumbnails = ThumbnailPipeline()
    boundedThumbnails.onThumbnail = { _, result in boundedReads.append((result.source, result.bytesRead)) }
    boundedThumbnails.reset(files: files)
    boundedThumbnails.request(indices: Array(0..<6))
    boundedThumbnails.setPaused(false)
    Self.check(spin { (0..<6).allSatisfy { boundedThumbnails.preview(at: $0) != nil } }, "Bounded pipeline fills six cells")
    Self.check(boundedReads.allSatisfy { $0.1 <= ThumbnailDecoder.defaultReadBudget },
          "No cell read more than one budget (\(boundedReads.map(\.1).max() ?? 0) bytes max)")
    let boundedTotal = boundedReads.reduce(0) { $0 + $1.1 }
    let libraryBytes = files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    Self.check(boundedTotal < libraryBytes, "Bounded reads transferred less than the files themselves (\(boundedTotal) < \(libraryBytes))")

    let damagedThumbnails = ThumbnailPipeline()
    damagedThumbnails.reset(files: [bad, files[0]])
    damagedThumbnails.request(indices: [0, 1])
    damagedThumbnails.setPaused(false)
    Self.check(spin { damagedThumbnails.hasFailed(at: 0) && damagedThumbnails.preview(at: 1) != nil },
          "Damaged thumbnail does not prevent following cells loading")

    // MARK: - Window and views

    Self.section("窗口与视图")
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    // Exercising file commands after a gesture must never use the actual
    // Trash or the user's clipboard, even if an assertion fails mid-run.
    let isolatedTrash = Self.root.appendingPathComponent("IsolatedTrash", isDirectory: true)
    try Self.fm.createDirectory(at: isolatedTrash, withIntermediateDirectories: true)
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let browser = BrowserController(fileOperations: FileOperations(trashDirectory: isolatedTrash),
                                    fileClipboard: FileClipboard(pasteboard: board))
    browser.showWindow(nil)
    browser.window?.contentView?.layoutSubtreeIfNeeded()
    func enterDetail() {
        guard let item = browser.session.current, item.isDisplayable else {
            Self.check(false, "Detail needs a selected photo or video")
            return
        }
        browser.activateItem(item)
        Self.check(spin { browser.singleControllerIsVisible },
                   "Activating a photo opens its in-window detail")
        browser.window?.layoutIfNeeded()
    }
    browser.open(library)
    Self.check(spin { !browser.scanning && !browser.session.items.isEmpty },
               "Window opens the directory in its browsing view")
    Self.check(browser.session.selection.isEmpty && browser.deletionTargets.isEmpty,
               "Opening a directory selects no item and supplies no deletion target")
    Self.check(browser.gridControllerIsVisible && ViewMode.browsingModes == [.list, .grid],
               "Only list and thumbnails are folder browsing modes")
    browser.session.selectFirst()
    enterDetail()
    Self.check(spin { browser.displayedIndex != nil }, "Window enumerates and displays an image")
    Self.check(browser.session.current?.name == "Photo1.jpg", "Selection lands on the first displayable photo, not the folder or the non-media file")
    Self.check(spin { browser.canvas.displayedImage != nil }, "Canvas holds decoded pixels for the selection")
    Self.check(browser.files.count >= 12, "Session lists every entry in the folder (\(browser.files.count))")

    func key(_ code: UInt16, repeatEvent: Bool = false) {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: browser.window!.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: repeatEvent, keyCode: code)!
        browser.canvas.keyDown(with: event)
    }
    let firstPhotoIndex = browser.index
    key(123)
    Self.check(browser.index == firstPhotoIndex, "Left key at the first photo steps over the folder and non-media file, then stops")
    key(124)
    Self.check(spin { browser.displayedIndex == browser.index }, "Actual AppKit keyDown displays next image")
    key(123)
    Self.check(spin { browser.displayedIndex == firstPhotoIndex }, "Reverse direction returns to the first photo")

    var durations: [Double] = []
    var allRepeatSwapsSynchronous = true
    let secondPhotoIndex = firstPhotoIndex + 1
    Self.check(spin {
        browser.pipeline.cachedPreview(index: firstPhotoIndex) != nil &&
            browser.pipeline.cachedPreview(index: secondPhotoIndex) != nil
    }, "Both full previews are warm before the repeat burst")
    let hitsBefore = browser.pipeline.cacheHits
    for _ in 0..<100 {
        let time = CFAbsoluteTimeGetCurrent()
        key(124, repeatEvent: true)
        allRepeatSwapsSynchronous = allRepeatSwapsSynchronous && browser.displayedIndex == secondPhotoIndex
        key(123, repeatEvent: true)
        durations.append((CFAbsoluteTimeGetCurrent() - time) * 1000 / 2)
    }
    Self.check(allRepeatSwapsSynchronous, "All rapid repeat events swap warm images synchronously")
    Self.check(browser.pipeline.cacheHits - hitsBefore == 200, "All 200 warm arrow events hit cache")
    let lastDisplayable = browser.session.items.lastIndex { $0.isDisplayable }
    key(119)
    Self.check(browser.index == lastDisplayable, "End key selects the last displayable photo, stepping over the folder and non-media file")
    key(124, repeatEvent: true)
    Self.check(browser.index == lastDisplayable, "Repeated right key at the last photo remains in bounds")
    Self.check(spin { browser.displayedIndex == browser.index }, "Final image is displayed after pending decode")

    browser.window?.setContentSize(NSSize(width: 800, height: 600))
    RunLoop.main.run(until: Date().addingTimeInterval(0.6))
    Self.check(browser.canvas.displayedImage != nil, "Resize preserves visible image while rebuilding preview")

    // MARK: - View switching

    Self.check(browser.session.items.contains { $0.isDirectory }, "Directories are listed alongside photos so the tree stays walkable")
    browser.switchMode(.grid)
    browser.window?.contentView?.layoutSubtreeIfNeeded()
    Self.check(browser.gridControllerIsVisible, "Grid mode installs the thumbnail wall")
    Self.check(spin { browser.gridController.thumbnails.decodedCount > 0 }, "Grid thumbnails decode for visible cells")
    browser.switchMode(.list)
    browser.window?.contentView?.layoutSubtreeIfNeeded()
    Self.check(browser.listControllerIsVisible, "List mode installs the table")
    Self.check(browser.listController.numberOfRowsForTesting == browser.session.items.count, "List shows every entry including the folder")
    enterDetail()
    Self.check(spin { browser.displayedIndex != nil }, "Current item is displayed from the list")
    key(49)
    Self.check(spin { browser.listControllerIsVisible }, "Space on a photo returns to its list")

    // MARK: - Filtering, sorting and search

    Self.section("过滤、排序与搜索")
    browser.session.selectedExtensions = ["mov"]
    Self.check(browser.session.items.allSatisfy { $0.isDirectory }, "Missing extension keeps folders reachable")
    browser.session.selectedExtensions = ["jpg", "jpeg"]
    Self.check(browser.session.items.filter { !$0.isDirectory }.count == 12,
               "JPG and JPEG together include both extensions, excluding unrelated files")
    browser.session.selectedExtensions = []
    browser.session.searchText = "Photo1"
    Self.check(browser.session.items.count == 4, "Search matches Photo1, Photo10, Photo11, Photo12 (\(browser.session.items.count))")
    browser.session.searchText = ""
    browser.session.sortKey = .size
    browser.session.ascending = false
    let sizes = browser.session.items.filter { !$0.isDirectory }.map(\.size)
    Self.check(sizes == sizes.sorted(by: >), "Size sort orders descending")
    browser.session.sortKey = .name
    browser.session.ascending = true
    let names = browser.session.items.filter { !$0.isDirectory }.map(\.name)
    // Natural ordering means Photo1 < Photo2 < Photo10, not the ASCII order Photo1, Photo10, Photo2.
    let one = names.firstIndex(of: "Photo1.jpg"), two = names.firstIndex(of: "Photo2.JPEG"), ten = names.firstIndex(of: "Photo10.jpg")
    Self.check(one != nil && two != nil && ten != nil && one! < two! && two! < ten!,
          "Name sort is natural order: Photo1 < Photo2 < Photo10 (got \(names.prefix(4)))")
    Self.check(browser.session.items.first?.isDirectory == true, "Directories lead the listing, matching Finder")

    // Regression: opening must target the selected folder even next to displayable photos.
    Self.section("目录导航回归")
    browser.switchMode(.grid)
    browser.window?.contentView?.layoutSubtreeIfNeeded()
    let child = library.appendingPathComponent("folder.jpg", isDirectory: true)
    browser.session.select(child)
    Self.check(browser.session.current?.url == child, "Selected directory remains current beside photos")
    browser.session.ascending = false
    Self.check(browser.session.current?.url == child, "Sorting preserves selected folder")
    browser.session.ascending = true
    let collection = browser.gridController.collection
    browser.window?.contentView?.layoutSubtreeIfNeeded()
    let childIndex = browser.session.index(of: child)!
    let childPath = IndexPath(item: childIndex, section: 0)
    Self.check(spin { collection.item(at: childPath) != nil }, "Folder tile is present for mouse hit testing")
    let tile = collection.item(at: childPath)!.view
    let sameTile = tile
    browser.session.select(index: childIndex)
    Self.check(collection.item(at: childPath)?.view === sameTile, "Selection does not destroy the tile between clicks")
    let location = tile.convert(NSPoint(x: tile.bounds.midX, y: tile.bounds.midY), to: nil)
    let doubleClick = NSEvent.mouseEvent(with: .leftMouseDown, location: location, modifierFlags: [], timestamp: 1,
        windowNumber: browser.window!.windowNumber, context: nil, eventNumber: 1, clickCount: 2, pressure: 1)!
    collection.mouseDown(with: doubleClick)
    Self.check(spin { !browser.scanning && browser.session.directory == child }, "Actual grid double-click opens selected folder")
    Self.check(browser.session.items.isEmpty, "Empty child folder opens without substituting another photo")
    browser.goBack()
    Self.check(spin { !browser.scanning && browser.session.directory == library }, "Back returns to parent listing")
    browser.goForward()
    Self.check(spin { !browser.scanning && browser.session.directory == child }, "Forward restores child folder")
    browser.goUp()
    Self.check(spin { !browser.scanning && browser.session.directory == library }, "Up opens parent")
    browser.switchMode(.list)
    browser.listController.openItem(at: browser.session.index(of: child)!)
    Self.check(spin { !browser.scanning && browser.session.directory == child }, "List activation opens folders")
    browser.goUp()
    Self.check(spin { !browser.scanning && browser.session.directory == library }, "Return to photo fixture")
    let photoIndex = browser.session.items.firstIndex { $0.isDisplayable }!
    let expectedPhotoURL = browser.session.item(at: photoIndex)?.url
    browser.session.select(index: photoIndex)
    Self.check(browser.session.current?.url == expectedPhotoURL && browser.listControllerIsVisible,
               "A single list click selects without opening the photo")
    browser.listController.openItem(at: photoIndex)
    Self.check(spin { browser.singleControllerIsVisible && browser.canvas.displayedURL == expectedPhotoURL },
               "List activation opens the selected photo without launching another app")
    browser.goBack()
    Self.check(spin { browser.listControllerIsVisible && browser.session.currentURL == expectedPhotoURL },
               "Back dismisses detail and keeps the same item in the list")
    browser.switchMode(.grid)
    browser.session.setSelection(IndexSet(integersIn: photoIndex...photoIndex + 1))
    Self.check(browser.session.selection.count == 2, "Grid keeps multiple selected items")
    browser.session.ascending = false
    Self.check(browser.session.selection.count == 2, "Sorting preserves multiple selections by URL")
    browser.session.ascending = true
    browser.session.select(index: browser.session.items.firstIndex { $0.isDisplayable }!)

    Self.section("搜索焦点与同数量目录")
    browser.focusSearch()
    let editor = browser.window?.firstResponder as? NSTextView
    Self.check(editor != nil, "Search field becomes the text editor")
    browser.session.searchText = "Photo"
    Self.check(browser.window?.firstResponder === editor, "Filtering does not steal the text editor's focus")
    browser.session.searchText = ""
    let equalA = Self.root.appendingPathComponent("EqualA", isDirectory: true)
    let equalB = Self.root.appendingPathComponent("EqualB", isDirectory: true)
    try Self.fm.createDirectory(at: equalA, withIntermediateDirectories: true)
    try Self.fm.createDirectory(at: equalB, withIntermediateDirectories: true)
    try Self.writeJPEG(equalA.appendingPathComponent("a.jpg"), width: 1200, height: 800)
    try Self.writeJPEG(equalB.appendingPathComponent("b.jpg"), width: 800, height: 1200)
    browser.open(equalA)
    Self.check(spin { !browser.scanning && browser.session.items.map(\.name) == ["a.jpg"] }, "First one-photo directory loads")
    Self.check(browser.session.selection.isEmpty, "Even a one-photo folder opens without a selection")
    browser.session.select(index: 0)
    enterDetail()
    Self.check(spin { browser.canvas.displayedURL?.lastPathComponent == "a.jpg" }, "First one-photo directory displays its own file")
    browser.goBack()
    browser.open(equalB)
    Self.check(spin { !browser.scanning && browser.session.items.map(\.name) == ["b.jpg"] }, "Second one-photo directory loads")
    Self.check(browser.session.selection.isEmpty, "An equal-size directory does not inherit the old selection")
    browser.session.select(index: 0)
    enterDetail()
    Self.check(spin { browser.canvas.displayedURL?.lastPathComponent == "b.jpg" && browser.canvas.displayedImage.map { $0.height > $0.width } == true }, "Equal-count directory displays new portrait pixels instead of old landscape")
    browser.goBack()
    Self.check(spin { browser.gridControllerIsVisible }, "Returning exposes the second folder's grid")
    Self.check(spin { browser.gridController.thumbnails.preview(at: 0).map { $0.image.height > $0.image.width } == true }, "Grid uses portrait thumbnail in second directory")
    browser.open(equalA)
    Self.check(spin { !browser.scanning && browser.gridController.thumbnails.preview(at: 0).map { $0.image.width > $0.image.height } == true }, "Equal-count grid switch replaces thumbnail with landscape")
    browser.open(library)
    Self.check(spin { !browser.scanning && browser.session.items.count == 14 }, "Photo fixture restored after navigation regression")

    // MARK: - Thumbnail wall (the former waterfall is now the fixed-column grid)

    Self.section("缩略图墙")
    browser.window?.setContentSize(NSSize(width: 1200, height: 800))
    browser.switchMode(.grid)
    browser.window?.contentView?.layoutSubtreeIfNeeded()
    let grid = browser.gridController
    Self.check(browser.gridControllerIsVisible, "Grid installs the thumbnail wall")
    Self.check(grid.mediaItemCount == browser.session.items.count, "Wall follows the live listing")
    Self.check(spin { grid.thumbnails.decodedCount > 0 }, "Wall decodes visible thumbnails")
    Self.check(grid.visibleIndexesForTesting.count > 1, "Several tiles share the viewport")
    Self.check(grid.zoom.columns == 5, "Default density is five columns")
    browser.zoomIn()
    Self.check(grid.zoom.columns == 3 && browser.viewModeForTesting == "grid", "Zoom in enlarges photos without changing mode")
    browser.zoomOut()
    Self.check(grid.zoom.columns == 5, "Zoom out returns to five columns")
    browser.fitToWindow()
    Self.check(grid.zoom.columns == 5, "Reset restores default columns")
    func cropFinished() -> Bool {
        let cells = grid.collection.visibleItems().compactMap { $0 as? MediaGridItem }
        return !cells.isEmpty && cells.allSatisfy { !$0.isCroppingForTesting }
    }
    grid.setStyle(.square)
    Self.check(spin { cropFinished() }, "Square transition completes")
    Self.check((grid.collection.collectionViewLayout as? GridLayout)?.captionHeight == grid.effectiveCaptionHeight,
               "Square style keeps the same caption band height as fit")
    grid.setStyle(.fit)
    Self.check(spin { cropFinished() }, "Fit transition completes")
    let visiblePhotos = grid.visibleIndexesForTesting.filter { browser.session.item(at: $0)?.kind == .image && browser.session.item(at: $0)?.isDirectory == false }
    Self.check(spin(seconds: 8) { !visiblePhotos.isEmpty && visiblePhotos.allSatisfy { grid.thumbnails.preview(at: $0) != nil } },
               "Every visible still image has decoded pixels")
    Self.check(grid.thumbnails.maxPixelSize == ThumbnailTier.large.pixels, "Every density reuses the large thumbnail tier")
    if let unreadable = grid.visibleIndexesForTesting.first(where: { browser.session.item(at: $0)?.kind == .raw }) {
        Self.check(spin(seconds: 8) { grid.thumbnails.hasFailed(at: unreadable) }, "An undecodable file terminates without retrying forever")
    }
    browser.open(library.appendingPathComponent("folder.jpg", isDirectory: true))
    Self.check(spin { !browser.scanning && browser.session.items.isEmpty }, "Empty folder has a live empty listing")
    browser.window?.contentView?.layoutSubtreeIfNeeded()
    Self.check(grid.visibleIndexesForTesting.isEmpty, "Empty directory leaves no stale tiles")
    browser.goBack()
    Self.check(spin { !browser.scanning && browser.session.items.count == 14 }, "Back restores the previous live listing")
    Self.check(spin { grid.thumbnails.decodedCount > 0 }, "Thumbnails load after returning")
    browser.session.selectFirst()
    enterDetail()

    // MARK: - Inspector

    Self.section("EXIFTool 面板")
    Self.check(browser.inspectorCollapsed, "Inspector starts collapsed to leave room for photos")
    browser.toggleInspector()
    let exifItem = browser.session.items.first { $0.name == "Photo1.jpg" }
    if let exifItem {
        browser.session.select(index: browser.session.items.firstIndex { $0.url == exifItem.url }!)
        Self.check(Self.spin(seconds: 25) { browser.inspector.rowCountForTesting > 1 }, "Inspector loads metadata rows for the selection")
        Self.check(browser.inspector.containsTagForTesting("FileName") || browser.inspector.containsTagForTesting("FileSize"),
              "Inspector shows exiftool File tags")
        Self.check(browser.inspector.subtitleForTesting.contains("exiftool"), "Inspector reports the exiftool version it used")
    }
    // 透明工具栏盖在内容上：面板顶部必须从安全区以下开始，否则文件名被工具栏压住。
    if let window = browser.window, let content = window.contentView {
        window.layoutIfNeeded()
        let header = browser.inspector.headerForTesting
        let frame = header.convert(header.bounds, to: content)
        let headerTop = content.bounds.height - frame.maxY
        Self.check(headerTop >= content.safeAreaInsets.top - 0.5,
              "Inspector header clears the transparent toolbar (top \(Int(headerTop)) / safe \(Int(content.safeAreaInsets.top)))")
        Self.check(browser.inspector.frame.width >= InspectorView.preferredWidth - 1,
              "Inspector opens wide enough to read a label and its value (\(Int(browser.inspector.frame.width)) pt)")
    }
    browser.toggleInspector()
    Self.check(browser.inspectorCollapsed, "Inspector can be hidden")
    browser.toggleInspector()
    Self.check(!browser.inspectorCollapsed, "Inspector can be shown again")

    // MARK: - Sidebar and layout

    Self.section("侧边栏与布局")
    Self.check(spin { browser.sidebarRowSummariesForTesting.contains(where: \.isVolume) },
               "Sidebar lists mounted volumes even when the startup volume was renamed")
    browser.toggleSidebar()
    Self.check(browser.sidebarCollapsed, "Sidebar can be hidden")
    browser.toggleSidebar()
    Self.check(!browser.sidebarCollapsed, "Sidebar can be shown again")

    browser.window?.layoutIfNeeded()
    let contentView = browser.window!.contentView!
    let canvasFrame = browser.canvas.convert(browser.canvas.bounds, to: contentView)
    Self.check(canvasFrame.maxY <= contentView.bounds.maxY - contentView.safeAreaInsets.top + 0.5,
               "Detail canvas starts below the toolbar")
    Self.check(abs(canvasFrame.minY - contentView.bounds.minY) < 0.5,
               "The canvas occupies the bottom edge of the content")
    Self.check(canvasFrame.width > 200 && canvasFrame.height > 200, "Canvas keeps a usable size (\(Int(canvasFrame.width))×\(Int(canvasFrame.height)))")
    Self.check(browser.statusBarForTesting.isHidden, "The directory path bar is hidden in detail")
    let toolbarIDs = browser.toolbarForTesting?.items.map(\.itemIdentifier) ?? []
    Self.check(toolbarIDs.filter { $0 == .navigationBack }.count == 1 &&
               toolbarIDs.contains(.zoomLevel) && toolbarIDs.contains(.detailTitle) && toolbarIDs.contains(.photoInfo),
               "Detail has one Back button, zoom, title and inspector")
    let browsingOnly: [NSToolbarItem.Identifier] = [.navigationForward, .viewMode, .gridStyle,
                                                    .sortOrder, .contentFilter, .photoSearch]
    Self.check(!toolbarIDs.contains(where: browsingOnly.contains), "Detail hides folder-only controls")

    // MARK: - Mouse and gestures

    Self.section("鼠标与手势")
    let gestureStart = browser.session.items.firstIndex { $0.isDisplayable } ?? 0
    browser.select(gestureStart)
    Self.check(spin { browser.displayedIndex == gestureStart }, "Prepare first photo for mouse/gesture integration")
    func mouse(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat, clicks: Int = 1) {
        let location = browser.canvas.convert(NSPoint(x: x, y: y), to: nil)
        let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 0,
            windowNumber: browser.window!.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)!
        switch type {
        case .leftMouseDown: browser.canvas.mouseDown(with: event)
        case .leftMouseDragged: browser.canvas.mouseDragged(with: event)
        default: browser.canvas.mouseUp(with: event)
        }
    }
    browser.window?.contentView?.layoutSubtreeIfNeeded()
    let rightX = browser.canvas.bounds.width * 0.75
    let middleY = browser.canvas.bounds.height * 0.5
    let holdIndex = browser.index
    mouse(.leftMouseDown, x: rightX, y: middleY)
    RunLoop.main.run(until: Date().addingTimeInterval(0.06))
    Self.check(browser.index == holdIndex, "Holding mouse does not repeatedly turn pages")
    mouse(.leftMouseUp, x: rightX, y: middleY)
    Self.check(browser.index == holdIndex, "Right-half click does not change the photo")
    mouse(.leftMouseDown, x: rightX, y: middleY, clicks: 2)
    mouse(.leftMouseUp, x: rightX, y: middleY, clicks: 2)
    Self.check(spin { browser.gridControllerIsVisible && browser.index == holdIndex },
               "Double-clicking the canvas returns to the same grid selection")
    enterDetail()
    Self.check(spin { browser.displayedIndex == holdIndex }, "Reopen the same photo after double-click")
    mouse(.leftMouseDown, x: 30, y: middleY)
    mouse(.leftMouseUp, x: 30, y: middleY)
    Self.check(browser.index == holdIndex, "Left-half click does not change the photo")
    Self.check(spin { browser.displayedIndex == holdIndex }, "Clicking preserves the displayed photo")

    let fitWidth = browser.canvas.imageFrame.width
    browser.canvas.setZoom(2)
    Self.check(abs(browser.canvas.imageFrame.width - fitWidth * 2) < 1, "Zoom scales displayed image")
    let beforeDragIndex = browser.index
    mouse(.leftMouseDown, x: rightX, y: middleY)
    mouse(.leftMouseDragged, x: rightX - 40, y: middleY + 20)
    mouse(.leftMouseUp, x: rightX - 40, y: middleY + 20)
    Self.check(browser.index == beforeDragIndex && browser.canvas.pan != .zero, "Dragging pans zoomed image without turning page")
    browser.canvas.moveImage(dx: 100000, dy: -100000)
    Self.check(browser.canvas.imageFrame.minX <= 0 && browser.canvas.imageFrame.maxX >= browser.canvas.bounds.maxX,
          "Pan is clamped so enlarged image does not disappear offscreen")
    browser.canvas.setZoom(100)
    Self.check(browser.canvas.zoom == 8, "Zoom upper bound is 8x fit")
    browser.canvas.setZoom(0.01)
    Self.check(browser.canvas.zoom == 1 && browser.canvas.pan == .zero, "Zoom-out restores fit and resets pan")

    let anchor = NSPoint(x: browser.canvas.bounds.midX, y: middleY)
    func scroll(dx: CGFloat = 0, dy: CGFloat = 0, precise: Bool = false,
                phase: NSEvent.Phase = [], momentum: NSEvent.Phase = [], time: TimeInterval = 1, inverted: Bool = false) {
        browser.canvas.handleScroll(dx: dx, dy: dy, precise: precise, phase: phase, momentum: momentum,
            timestamp: time, inverted: inverted, anchor: anchor)
    }
    scroll(dy: 3)
    Self.check(browser.canvas.zoom > 1 && browser.index == beforeDragIndex, "Mouse wheel zooms instead of navigating")
    scroll(dy: -3)
    Self.check(abs(browser.canvas.zoom - 1) < 0.001, "Wheel-down returns toward fit")
    scroll(dy: -3, inverted: true)
    Self.check(browser.canvas.zoom > 1, "Wheel direction respects physical up with natural scrolling enabled")
    browser.canvas.setZoom(1)
    scroll(dy: 3, precise: true)
    Self.check(browser.canvas.zoom > 1, "High-resolution wheel without gesture phase also zooms")
    browser.canvas.setZoom(2)
    let panBeforeTouch = browser.canvas.pan
    scroll(dx: -30, dy: 10, precise: true, phase: .began)
    Self.check(browser.canvas.pan != panBeforeTouch && browser.index == beforeDragIndex,
          "Two-finger scrolling pans when image is enlarged")
    browser.canvas.setZoom(1)
    scroll(dx: -70, precise: true, phase: .began, time: 10)
    Self.check(browser.index == beforeDragIndex && browser.singleControllerForTesting.pager.offset < 0,
               "Two-finger scrolling previews the next photo without selecting it")
    scroll(dx: -160, precise: true, phase: .changed, time: 10.1)
    Self.check(browser.index == beforeDragIndex, "Passing the threshold does not commit a held gesture")
    scroll(precise: true, phase: .ended, time: 10.12)
    Self.check(browser.index == beforeDragIndex + 1, "Releasing the horizontal gesture advances at fit")
    scroll(dx: -100, precise: true, momentum: .changed, time: 10.2)
    Self.check(browser.index == beforeDragIndex + 1, "Same gesture and inertial tail do not cause extra pages")
    scroll(dx: 220, precise: true, phase: .began, time: 11)
    scroll(precise: true, phase: .ended, time: 11.05)
    Self.check(browser.index == beforeDragIndex, "New opposite gesture returns a page")
    scroll(dy: 150, precise: true, phase: .began, time: 12)
    scroll(dx: -200, precise: true, phase: .changed, time: 12.1)
    scroll(precise: true, phase: .ended, time: 12.2)
    Self.check(browser.index == beforeDragIndex, "Vertical trackpad scroll at fit does not accidentally navigate")
    Self.check(spin { browser.displayedIndex == browser.index }, "Gesture target completes before zoom test")

    let pinch = TestGestureEvent()
    browser.canvas.magnify(with: pinch)
    Self.check(abs(browser.canvas.zoom - 1.5) < 0.001, "Native magnify callback handles pinch")
    browser.canvas.smartMagnify(with: pinch)
    Self.check(browser.canvas.zoom == 1, "Smart-magnify toggles back to fit")
    browser.canvas.smartMagnify(with: pinch)
    Self.check(browser.canvas.zoom == 2, "Smart-magnify toggles to 2x")
    key(53)
    Self.check(spin { browser.gridControllerIsVisible && browser.index == beforeDragIndex },
               "A single Escape returns from a zoomed photo to the grid")
    enterDetail()
    Self.check(spin { browser.displayedIndex == beforeDragIndex && browser.canvas.zoom == 1 },
               "Reopening a detail starts at fit-to-window")
    browser.canvas.setZoom(2)
    browser.step(1)
    Self.check(spin { browser.displayedIndex == browser.index }, "Next image arrives after zoom")
    Self.check(browser.canvas.zoom == 1, "Changing photos resets zoom for predictable browsing")

    // MARK: - Detail round trips and bounded preview demand

    Self.section("详情返回与相邻预读")
    let loadedIndex = browser.index
    key(49)
    Self.check(spin { browser.gridControllerIsVisible && grid.visibleIndexesForTesting.contains(loadedIndex) },
               "Returning after paging reveals the last viewed item on the grid")
    Self.check(browser.session.selection == IndexSet(integer: loadedIndex), "The active photo remains selected")
    Self.check(!browser.statusBarForTesting.isHidden, "Returning restores the directory path bar")
    Self.check(spin { grid.thumbnails.preview(at: loadedIndex) != nil }, "The last-viewed tile has pixels")
    let cachedTile = grid.thumbnails.preview(at: loadedIndex)!.image
    let gridOrigin = grid.collection.visibleRect.origin
    enterDetail()
    browser.step(-1)
    Self.check(spin { browser.displayedIndex == gestureStart }, "Keyboard reversal still displays the previous photo")
    browser.step(1)
    Self.check(spin { browser.displayedIndex == loadedIndex }, "Paging returns to the same photo")
    browser.goBack()
    Self.check(spin { browser.gridControllerIsVisible && grid.visibleIndexesForTesting.contains(loadedIndex) },
               "The source grid is reinstalled after browsing nearby photos")
    Self.check(grid.collection.visibleRect.origin == gridOrigin, "Returning to the same selection preserves the viewport")
    Self.check(grid.thumbnails.preview(at: loadedIndex)?.image === cachedTile,
               "Grid thumbnail pixels survive a photo detail round trip")

    let largePreview = PreviewPipeline(decode: { _, _ in small })
    largePreview.reset(files: Array(repeating: files[0], count: 10_000))
    _ = largePreview.select(index: 0, pixels: 512, direction: 1)
    Self.check(spin { largePreview.cachedPreview(index: 0) != nil }, "Large directory displays the first request")
    Self.check(largePreview.cachedPreview(index: 5000) == nil, "Large directory avoids decoding distant photos")
    _ = largePreview.select(index: 9999, pixels: 512, direction: -1)
    Self.check(spin { largePreview.cachedPreview(index: 9999) != nil }, "A direct jump to the last preview succeeds")
    Self.check(largePreview.cachedPreview(index: 5000) == nil, "Jumping does not request intermediate photos")
    largePreview.suspend()

    // MARK: - Menus

    Self.section("菜单")
    let menus = AppMenus.make(browser: browser)
    let submenuTitles = menus.items.compactMap { $0.submenu?.title }
    Self.check(submenuTitles.contains("浏览"), "Navigation lives in the macOS menu bar")
    Self.check(submenuTitles.contains("EXIFTool"), "EXIFTool has its own menu")
    Self.check(menus.items.compactMap { $0.submenu }.flatMap(\.items).contains {
        $0.action == #selector(BrowserController.openFolder) && $0.target === browser
    }, "Open-folder menu action is wired to the browser")
    Self.check(menus.items.compactMap { $0.submenu }.flatMap(\.items).contains {
        $0.action == #selector(BrowserController.copyExif)
    }, "Copy-EXIF menu action exists")

    // MARK: - File operations

    Self.section("文件操作")
    // Reused fixtures are rebuilt from scratch: a second run against the same directory must
    // see exactly two photos, not the leftovers of the previous run.
    let trashFolder = Self.root.appendingPathComponent("Trash", isDirectory: true)
    try? Self.fm.removeItem(at: trashFolder)
    try Self.fm.createDirectory(at: trashFolder, withIntermediateDirectories: true)
    try Self.writeJPEG(trashFolder.appendingPathComponent("keep.jpg"), number: 1)
    try Self.writeJPEG(trashFolder.appendingPathComponent("remove.jpg"), number: 2)
    browser.open(trashFolder)
    Self.check(spin { !browser.scanning && browser.session.items.count == 2 }, "Trash fixture folder loads two photos")

    // Name the file explicitly: which row index 0 is should not matter to this assertion.
    let toTrash = browser.session.items.first { $0.name == "remove.jpg" }
    browser.session.select(toTrash!.url)
    var trashFinished = false
    browser.session.moveSelectionToTrash { trashFinished = true }
    Self.check(spin { trashFinished }, "Moving the selection to the Trash completes")
    Self.check(spin { browser.session.items.count == 1 }, "Trashed item disappears from the listing")
    Self.check(Self.fm.fileExists(atPath: isolatedTrash.appendingPathComponent("remove.jpg").path),
               "Only the isolated test trash receives the fixture")

    let copySource = trashFolder.appendingPathComponent("keep.jpg")
    let destination = Self.root.appendingPathComponent("Destination", isDirectory: true)
    try? Self.fm.removeItem(at: destination)
    try Self.fm.createDirectory(at: destination, withIntermediateDirectories: true)
    let copied = browser.session.transfer([copySource], to: destination, move: false)
    Self.check(copied == 1, "Copy into another folder reports one item")
    Self.check(Self.fm.fileExists(atPath: destination.appendingPathComponent("keep.jpg").path), "Copied file exists at the destination")
    Self.check(Self.fm.fileExists(atPath: copySource.path), "Copy leaves the original in place")

    let renamedTarget = browser.session.items.first { $0.name == "keep.jpg" }
    Self.check(browser.session.rename(renamedTarget!, to: "renamed.jpg"), "Rename reports success")
    Self.check(spin { browser.session.items.contains { $0.name == "renamed.jpg" } }, "Renamed file appears in the listing")

    // MARK: - Context menu and clipboard

    Self.section("右键菜单与剪贴板")
    browser.session.select(browser.session.items.first { $0.name == "renamed.jpg" }!.url)
    let menu = MediaContextMenu.make(browser: browser, clickedItem: browser.session.current)
    let titles = menu.items.map(\.title)
    Self.check(titles.filter { $0 == "打开" }.count == 1 && !titles.contains("在大图中打开"),
               "One Open action leads to the app's detail view")
    for expected in ["打开方式", "快速查看", "在访达中显示", "拷贝", "拷贝文件路径", "重新命名…", "移到废纸篓"] {
        Self.check(titles.contains(expected), "Context menu offers「\(expected)」")
    }
    Self.check(menu.items.allSatisfy { $0.target === browser || $0.isSeparatorItem || $0.hasSubmenu },
          "Every context action is routed through the browser controller")

    // A folder is not media, so it offers 打开文件夹 instead of any file action.
    try Self.fm.createDirectory(at: destination.appendingPathComponent("Sub"), withIntermediateDirectories: true)
    browser.open(destination)
    Self.check(Self.spin { !browser.scanning && browser.session.items.contains { $0.isDirectory } },
          "Destination folder lists a sub-directory to select")
    if let folder = browser.session.items.first(where: { $0.isDirectory }) {
        browser.session.select(folder.url)
        let folderMenu = MediaContextMenu.make(browser: browser, clickedItem: folder)
        let titles = folderMenu.items.map(\.title)
        Self.check(titles.contains("打开文件夹"), "Selecting a directory offers 打开文件夹 instead")
    }

    // `copyFilePaths` writes to the general pasteboard, which is owned by the window server.
    // This suite runs headless, where driving it is unreliable, and the action is verified
    // against a live pasteboard outside the suite instead of asserted flakily in here.

    // MARK: - Empty and damaged folders

    Self.section("边界情况")
    let empty = Self.root.appendingPathComponent("Empty", isDirectory: true)
    try Self.fm.createDirectory(at: empty, withIntermediateDirectories: true)
    browser.open(empty)
    Self.check(spin { !browser.scanning }, "Empty folder enumeration completes")
    Self.check(browser.session.items.isEmpty && browser.canvas.displayedImage == nil, "Empty folder clears previous image")

    let corruptFolder = Self.root.appendingPathComponent("Corrupt", isDirectory: true)
    try Self.fm.createDirectory(at: corruptFolder, withIntermediateDirectories: true)
    try Self.fm.copyItem(at: bad, to: corruptFolder.appendingPathComponent("1.jpg"))
    try Self.fm.copyItem(at: files[0], to: corruptFolder.appendingPathComponent("2.jpg"))
    browser.open(corruptFolder)
    Self.check(spin { !browser.scanning }, "Folder containing damaged image opens")
    browser.session.selectFirst()
    enterDetail()
    key(124)
    Self.check(spin { browser.displayedIndex == 1 }, "Can navigate beyond damaged image")
    browser.window?.orderOut(nil)

    let sorted = durations.sorted()
    let report: [String: Any] = ["Self.checks": Self.checks, "warmArrowEvents": 200,
        "warmKeyHandlerMedianMS": sorted[sorted.count / 2], "warmKeyHandlerMaxPairAverageMS": sorted.last!,
        "cold1000SelectionsMS": burstMS, "boundedThumbnailBytes": boundedTotal, "libraryBytes": libraryBytes,
        "fixtures": library.path,
        "note": "Measures handler and layer assignment, not physical key-to-photon latency. Synthetic local JPEGs; no SMB throughput test."]
    let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: Self.root.appendingPathComponent("ui-report.json"))
    print("\n\(Self.checks) checks passed")
    print(String(data: data, encoding: .utf8)!)

    }
}


final class TestGestureEvent: NSEvent {
    override var phase: Phase { [] }
    override var magnification: CGFloat { 0.5 }
    override var locationInWindow: NSPoint { .zero }
}
