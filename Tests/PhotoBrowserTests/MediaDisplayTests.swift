import XCTest
import AppKit
import AVFoundation
@testable import PhotoBrowser
@testable import PhotoBrowserCore

/// What the window shows for a file that is not a plain photo: video frames and lengths, the
/// system's icon and the extension for everything else — plus the inspector's geometry, which the
/// transparent toolbar used to cover.
final class MediaDisplayTests: WallTestCase {

    @MainActor
    func testGridDragCarriesOneAccentFolderOrItsDisplayedCover() throws {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        browser.open(library)
        XCTAssertTrue(spin { !browser.scanning })
        window.layoutIfNeeded()
        let cv = browser.gridController.collection
        let index = try XCTUnwrap(browser.session.items.firstIndex(where: \.isDirectory))
        let cell = try XCTUnwrap(cv.item(at: IndexPath(item: index, section: 0)) as? MediaGridItem)
        let point = NSPoint(x: 120, y: 85)
        let file = try XCTUnwrap(browser.session.items.firstIndex(where: { $0.isPhoto }))
        browser.session.setSelection(IndexSet([index, file]))
        func preview() throws -> NSImage {
            let drag = try XCTUnwrap(cv.dragItems?(index, point))
            XCTAssertEqual(drag.originals, browser.session.selectedItems)
            XCTAssertEqual(drag.items.count, 2)
            let images = drag.items.compactMap { $0.imageComponents?.first?.contents as? NSImage }
            XCTAssertEqual(images.count, 1)
            let image = try XCTUnwrap(images.first)
            let frame = try XCTUnwrap(drag.items.first?.draggingFrame)
            XCTAssertEqual(frame.size, image.size)
            XCTAssertEqual(frame.midX, point.x, accuracy: 0.01)
            XCTAssertEqual(frame.midY, point.y, accuracy: 0.01)
            return image
        }

        let folder = try preview()
        XCTAssertFalse(folder.isTemplate)
        XCTAssertGreaterThanOrEqual(folder.size.width, 48)
        let pixels = try XCTUnwrap(folder.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let bitmap = NSBitmapImageRep(cgImage: pixels)
        let color = try XCTUnwrap(bitmap.colorAt(x: pixels.width / 2, y: pixels.height / 2)?.usingColorSpace(.sRGB))
        let accent = try XCTUnwrap(NSColor.controlAccentColor.usingColorSpace(.sRGB))
        XCTAssertEqual(color.redComponent, accent.redComponent, accuracy: 0.03)
        XCTAssertEqual(color.greenComponent, accent.greenComponent, accuracy: 0.03)
        XCTAssertEqual(color.blueComponent, accent.blueComponent, accuracy: 0.03)
        XCTAssertGreaterThan(color.alphaComponent, 0.95)

        let photo = try PreviewDecoder.decode(url: browser.session.items[file].url, maxPixelSize: 160)
        let cover = try XCTUnwrap(FolderPreviewProvider.compose(images: [photo.image], pixelSize: 60))
        cell.applyFolderPreview(cover)
        let artwork = try preview()
        XCTAssertEqual(artwork.size, NSSize(width: 96, height: 96))
        let drawn = try XCTUnwrap(artwork.cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertEqual(NSBitmapImageRep(cgImage: drawn).colorAt(x: 0, y: 0)?.alphaComponent, 0)
        XCTAssertTrue(cell.folderPreviewImage === cover)
    }

    @MainActor
    func testDocumentAndAudioDragUseTheTypeIconAtBothScales() throws {
        for name in ["Note.md", "Audio.wav"] {
            let url = library.appendingPathComponent(name, isDirectory: false)
            let item = MediaItem(url: url, name: name, kind: MediaKind(extension: url.pathExtension),
                                 isDirectory: false, size: 0, modified: .distantPast, created: .distantPast, fileID: 0)
            let source = try XCTUnwrap(MediaIcon.documentIcon(for: item))
            let originalSize = source.size
            for scale: CGFloat in [1, 2] {
                let preview = try XCTUnwrap(GridArtwork.dragPreview(for: item, thumbnail: nil, scale: scale))
                let actual = try XCTUnwrap(preview.cgImage(forProposedRect: nil, context: nil, hints: nil))
                let expected = try XCTUnwrap(GridArtwork.pixels(source, tint: nil, edge: 72 * scale))
                XCTAssertEqual(actual.width, Int(72 * scale))
                XCTAssertEqual(actual.dataProvider?.data as Data?, expected.dataProvider?.data as Data?)
                XCTAssertEqual(source.size, originalSize)
            }
        }
    }

    func testSelectedFolderIconKeepsReadableBackgroundStyle() throws {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        browser.switchMode(.list)
        browser.open(library)
        XCTAssertTrue(spin { !browser.scanning && !browser.session.items.isEmpty })
        let index = try XCTUnwrap(browser.session.items.firstIndex { $0.isDirectory })
        let table = browser.listController.table
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            window.makeFirstResponder(table)
            table.scrollRowToVisible(index)
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.04))
            let row = try XCTUnwrap(table.rowView(atRow: index, makeIfNecessary: true))
            XCTAssertTrue(row.isSelected)
            let cell = try XCTUnwrap(table.view(atColumn: 0, row: index, makeIfNecessary: true) as? NSTableCellView)
            let icon = try XCTUnwrap(cell.subviews.compactMap { $0 as? NSImageView }.first)
            XCTAssertNotNil(icon.image)
            XCTAssertNil(icon.layer?.backgroundColor, "图标下面不能再铺一张白色卡片")
            // Exercise both AppKit states even when the test runner isn't the active app.
            for emphasized in [true, false] {
                row.isEmphasized = emphasized
                XCTAssertEqual(row.isEmphasized, emphasized)
                XCTAssertEqual(row.interiorBackgroundStyle, emphasized ? .emphasized : .normal)
                XCTAssertEqual(cell.textField?.textColor, emphasized ? .alternateSelectedControlTextColor : .labelColor)
                XCTAssertEqual(icon.contentTintColor, emphasized ? .alternateSelectedControlTextColor : .controlAccentColor)
            }
        }
    }

    @MainActor
    func testGridSelectionTracksFocusWithoutChangingPhotoGeometry() throws {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        browser.open(library)
        let grid = browser.gridController
        grid.setShowsFilenames(true)
        XCTAssertTrue(spin { !browser.scanning && !browser.session.items.isEmpty })
        let index = try XCTUnwrap(browser.session.items.firstIndex(where: \.isPhoto))
        browser.session.select(index: index)
        XCTAssertTrue(window.makeFirstResponder(grid.collection))
        XCTAssertTrue(spin { grid.thumbnail(at: index) != nil })
        window.layoutIfNeeded()
        let path = IndexPath(item: index, section: 0)
        let cell = try XCTUnwrap(grid.collection.item(at: path) as? MediaGridItem)
        let frame = cell.photoFrameInCollection
        let offset = grid.collection.visibleRect.origin
        XCTAssertTrue(cell.isSelected)
        XCTAssertEqual(cell.selectionBorderWidthForTesting, 3)
        let highlight = cell.fileCaptionBackgroundFrameForTesting
        let text = try XCTUnwrap(cell.view.layer?.sublayers?.compactMap { $0 as? CATextLayer }
            .first { ($0.string as? String) == cell.fileCaptionTextForTesting })
        XCTAssertEqual(text.alignmentMode, .center)
        XCTAssertEqual(text.frame.midX, cell.view.bounds.midX, accuracy: 0.5)
        XCTAssertEqual(highlight.midX, text.frame.midX, accuracy: 0.5)
        XCTAssertEqual(highlight.midY, text.frame.midY, accuracy: 0.5)
        XCTAssertGreaterThan(highlight.width, 0)
        XCTAssertLessThan(highlight.width, cell.view.bounds.width - 4, "短文件名只高亮文字附近")
        XCTAssertLessThanOrEqual(highlight.maxY, cell.thumbFrameForTesting.minY)
        let center = NSPoint(x: highlight.midX, y: highlight.midY)
        let blank = NSPoint(x: highlight.minX / 2, y: highlight.midY)
        XCTAssertEqual(grid.collection.photoHitTest?(cell.view.convert(center, to: grid.collection)), index)
        XCTAssertFalse(cell.containsPhoto(atCellPoint: blank), "文件名左右的留白仍可起框")
        if window.isKeyWindow {
            cell.view.effectiveAppearance.performAsCurrentDrawingAppearance {
                XCTAssertEqual(cell.selectionBorderColorForTesting, NSColor.selectedContentBackgroundColor.cgColor)
                XCTAssertEqual(cell.fileCaptionBackgroundForTesting, NSColor.selectedContentBackgroundColor.cgColor)
                XCTAssertEqual(cell.fileCaptionColorForTesting, NSColor.alternateSelectedControlTextColor.cgColor)
            }
        }
        XCTAssertTrue(window.makeFirstResponder(nil))
        cell.view.effectiveAppearance.performAsCurrentDrawingAppearance {
            XCTAssertEqual(cell.selectionBorderColorForTesting, NSColor.unemphasizedSelectedContentBackgroundColor.cgColor)
            XCTAssertEqual(cell.fileCaptionBackgroundForTesting, NSColor.unemphasizedSelectedContentBackgroundColor.cgColor)
            XCTAssertEqual(cell.fileCaptionColorForTesting, NSColor.labelColor.cgColor)
        }
        XCTAssertEqual(cell.fileCaptionBackgroundFrameForTesting, highlight)
        XCTAssertEqual(cell.photoFrameInCollection, frame)
        XCTAssertEqual(grid.collection.visibleRect.origin, offset)
        XCTAssertEqual(browser.session.selection, IndexSet(integer: index))
        browser.session.clearSelection()
        XCTAssertEqual(cell.selectionBorderWidthForTesting, 0)
        XCTAssertNil(cell.fileCaptionBackgroundForTesting)
        XCTAssertTrue(cell.containsPhoto(atCellPoint: center))
        XCTAssertFalse(cell.containsPhoto(atCellPoint: blank))
        XCTAssertEqual(cell.photoFrameInCollection, frame)
        cell.view.effectiveAppearance.performAsCurrentDrawingAppearance {
            XCTAssertEqual(cell.fileCaptionColorForTesting, NSColor.secondaryLabelColor.cgColor)
        }
    }

    @MainActor
    func testHidingSelectedFilenameClearsItsHighlightButKeepsThePhotoOutline() throws {
        let photo = try XCTUnwrap(MediaEnumerator.scan(library).first(where: \.isPhoto))
        let cell = MediaGridItem()
        cell.loadView()
        cell.view.frame = NSRect(x: 0, y: 0, width: 160, height: 160 + GridZoom.five.captionHeight + 4)
        cell.applyMetrics(.five, style: .fit, photoArea: 160)
        cell.configure(item: photo, thumbnail: try PreviewDecoder.decode(url: photo.url, maxPixelSize: 160).image)
        cell.isSelected = true
        XCTAssertNotNil(cell.fileCaptionBackgroundForTesting)
        cell.applyMetrics(.five, style: .fit, photoArea: 160, showsFilenames: false)
        XCTAssertTrue(cell.fileCaptionTextForTesting.isEmpty)
        XCTAssertNil(cell.fileCaptionBackgroundForTesting)
        XCTAssertEqual(cell.selectionBorderWidthForTesting, 3)
        cell.applyMetrics(.five, style: .fit, photoArea: 160, showsFilenames: true)
        XCTAssertNotNil(cell.fileCaptionBackgroundForTesting)
    }

    // MARK: - Kinds

    func testForeignVideoContainersAreVideosButNotPlayable() {
        XCTAssertEqual(MediaKind(extension: "mkv"), .video)
        XCTAssertEqual(MediaKind(extension: "MKV"), .video)
        XCTAssertEqual(MediaKind(extension: "avi"), .video)
        XCTAssertEqual(MediaKind(extension: "webm"), .video)
        XCTAssertTrue(MediaKind(extension: "mp4").isPlayable)
        XCTAssertTrue(MediaKind(extension: "mov").isPlayable)
        XCTAssertTrue(MediaKind(extension: "mp3").isPlayable)
        XCTAssertTrue(MediaKind(extension: "mp3").hasPoster == false, "音频没有自己的画面")
        XCTAssertTrue(MediaKind(extension: "mp4").hasPoster)

        XCTAssertTrue(MediaKind.isNativelyPlayable(videoExtension: "mp4"))
        XCTAssertTrue(MediaKind.isNativelyPlayable(videoExtension: "MOV"))
        XCTAssertFalse(MediaKind.isNativelyPlayable(videoExtension: "mkv"),
                       "系统打不开的容器不能交给 AVFoundation 去试")
        XCTAssertFalse(MediaKind(extension: "txt").isMedia, "扩展名表不能把文档吃成媒体")
    }

    func testVideoItemReportsWhetherTheSystemCanPlayIt() {
        let playable = MediaItem(url: URL(fileURLWithPath: "/tmp/clip.mp4"), name: "clip.mp4", kind: .video,
                                 isDirectory: false, size: 1, modified: Date(), created: Date(), fileID: 0)
        let foreign = MediaItem(url: URL(fileURLWithPath: "/tmp/clip.mkv"), name: "clip.mkv", kind: .video,
                                isDirectory: false, size: 1, modified: Date(), created: Date(), fileID: 0)
        XCTAssertTrue(playable.isNativelyPlayableVideo)
        XCTAssertFalse(foreign.isNativelyPlayableVideo)
        XCTAssertTrue(foreign.isPlayable, "打不开的容器仍然是视频，只是播不了")
    }

    // MARK: - Icons and badges

    @MainActor
    func testTilesSayWhatAnUnknownFileIs() {
        let script = MediaItem(url: URL(fileURLWithPath: "/tmp/clean.py"), name: "clean.py", kind: .other,
                               isDirectory: false, size: 1, modified: Date(), created: Date(), fileID: 0)
        XCTAssertEqual(MediaIcon.badgeText(for: script), "PY", "没有画面可画的格子必须说出它是什么")
        XCTAssertNotNil(MediaIcon.documentIcon(for: script), "其他类型用系统图标，不用一个通用照片符号")
        XCTAssertTrue(MediaIcon.prefersDocumentIcon(for: script))

        let noExtension = MediaItem(url: URL(fileURLWithPath: "/tmp/网络"), name: "网络", kind: .other,
                                    isDirectory: false, size: 1, modified: Date(), created: Date(), fileID: 0)
        XCTAssertEqual(MediaIcon.badgeText(for: noExtension), "文件")

        let photo = MediaItem(url: URL(fileURLWithPath: "/tmp/a.jpg"), name: "a.jpg", kind: .image,
                              isDirectory: false, size: 1, modified: Date(), created: Date(), fileID: 0)
        XCTAssertNil(MediaIcon.badgeText(for: photo), "照片画它自己，不挂标签")
        XCTAssertNil(MediaIcon.documentIcon(for: photo))
        let folder = MediaItem(url: library.appendingPathComponent("2023-12-16", isDirectory: true), name: "2023-12-16",
                               kind: .other, isDirectory: true, size: 0, modified: Date(), created: Date(), fileID: 0)

        let foreignVideo = MediaItem(url: URL(fileURLWithPath: "/tmp/a.mkv"), name: "a.mkv", kind: .video,
                                     isDirectory: false, size: 1, modified: Date(), created: Date(), fileID: 0)
        XCTAssertEqual(MediaIcon.badgeText(for: foreignVideo), "MKV", "播不了的视频要标出容器类型")

        let playableVideo = MediaItem(url: library.appendingPathComponent("a.mp4"), name: "a.mp4", kind: .video,
                                      isDirectory: false, size: 1, modified: Date(), created: Date(), fileID: 0)
        XCTAssertNil(MediaIcon.badgeText(for: playableVideo), "能播的视频画画面和时长")

        let cell = MediaGridItem()
        cell.loadView()
        cell.view.frame = CGRect(x: 0, y: 0, width: 76, height: 95)
        cell.applyMetrics(.nine, style: .fit, photoArea: 76, showsFilenames: false)
        for item in [folder, script, noExtension, photo, foreignVideo, playableVideo, folder] {
            cell.configure(item: item, thumbnail: nil)
            XCTAssertEqual(cell.view.toolTip, item.name, "格子复用后也应只提示当前项目的完整名称")
        }
    }

    // MARK: - Video posters

    func testMalformedDurationDoesNotOverflowTheTimeLabel() {
        for value in [Double.greatestFiniteMagnitude, Double(Int.max), .infinity, .nan, -1] {
            let info = VideoPosterInfo(duration: value, pixelSize: .zero)
            XCTAssertFalse(info.hasDuration)
            XCTAssertEqual(info.durationText, "")
        }
        XCTAssertEqual(VideoPosterInfo.durationText(of: 3705), "1:01:45")
    }

    @MainActor
    func testFailedVideoWaitsForExplicitRetryOfTheCurrentFile() throws {
        let file = try makeVideo(in: library, named: "Retry.mp4", seconds: 2)
        let data = try Data(contentsOf: file)
        try Data(repeating: 0, count: data.count).write(to: file)
        let session = BrowserSession()
        let controller = SinglePhotoViewController(session: session)
        _ = controller.view
        controller.setThumbnailsAllowed(true)
        defer { controller.setThumbnailsAllowed(false) }
        session.load(library)
        XCTAssertTrue(spin { !session.isLoading })
        session.select(file)
        let item = try XCTUnwrap(session.current)
        controller.showSelection()
        XCTAssertTrue(spin { controller.visibleNoticeForTesting?.hasPrefix(L("无法播放：")) == true })
        let message = controller.visibleNoticeForTesting
        controller.showSelection()
        XCTAssertEqual(controller.visibleNoticeForTesting, message)
        XCTAssertFalse(controller.retryPlayback(afterRecoveryOf: [library]))
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: data)
        try handle.close()
        try fm.setAttributes([.modificationDate: item.modified], ofItemAtPath: file.path)
        XCTAssertTrue(item.version.matches(ThumbnailCache.stamp(of: file)))
        controller.handleSpace()
        XCTAssertTrue(spin { controller.playerForTesting?.currentItem?.status == .readyToPlay })
        let player = try XCTUnwrap(controller.playerForTesting)
        XCTAssertFalse(controller.retryPlayback(afterRecoveryOf: [file]))
        controller.pauseForMiniaturization()
        XCTAssertEqual(player.rate, 0)
        XCTAssertTrue(player === controller.playerForTesting)
    }

    @MainActor
    func testBrokenMovieWithCachedPosterReportsFailureAndDoesNotLeakIntoNextPhoto() throws {
        let movie = library.appendingPathComponent("damaged.mov")
        try Data("not a movie".utf8).write(to: movie)
        let session = BrowserSession()
        let controller = SinglePhotoViewController(session: session)
        _ = controller.view
        controller.setThumbnailsAllowed(true)
        defer { controller.setThumbnailsAllowed(false) }
        session.load(library)
        XCTAssertTrue(spin { !session.isLoading })
        let photo = try XCTUnwrap(session.items.first { $0.isPhoto })
        let poster = try PreviewDecoder.decode(url: photo.url, maxPixelSize: 160).image
        controller.backdropProvider = { _, item in item.url == movie ? poster : nil }
        session.select(movie)
        controller.showSelection()
        XCTAssertTrue(controller.canvas.displayedImage === poster)
        XCTAssertTrue(spin { controller.visibleNoticeForTesting?.hasPrefix(L("无法播放：")) == true })
        XCTAssertNil(controller.playerForTesting)
        XCTAssertNil(controller.canvas.displayedURL)
        XCTAssertTrue(controller.playbackControlsForTesting.bar.isHidden)
        session.select(photo.url)
        controller.showSelection()
        XCTAssertTrue(spin { controller.canvas.displayedURL == photo.url })
        XCTAssertNil(controller.visibleNoticeForTesting)
    }

    @MainActor
    func testActivatingNativeVideoStaysInBrowserAndReturnsToList() throws {
        let directory = root.appendingPathComponent("Clips", isDirectory: true)
        let url = try makeVideo(in: directory, named: "Clip.mp4", seconds: 2)
        let browser = BrowserController()
        browser.showWindow(nil)
        defer { browser.window?.orderOut(nil) }
        browser.switchMode(.list)
        browser.open(directory)
        XCTAssertTrue(spin { !browser.scanning && browser.session.items.count == 1 })
        browser.listController.openItem(at: 0)
        XCTAssertTrue(browser.singleControllerIsVisible)
        XCTAssertTrue(spin {
            browser.canvas.displayedURL == url &&
                browser.singleControllerForTesting.playerForTesting?.currentItem?.status == .readyToPlay
        })
        browser.goBack()
        XCTAssertTrue(browser.listControllerIsVisible)
        XCTAssertEqual(browser.session.currentURL, url)
    }

    func testVideoPosterAndDurationComeFromTheFile() throws {
        let url = try makeVideo(named: "poster.mp4", seconds: 2)
        let poster = try VideoPosterStore.shared.poster(for: url, maxPixelSize: 256)
        XCTAssertGreaterThan(poster.image.width, 0)
        XCTAssertGreaterThan(poster.image.height, 0)
        XCTAssertEqual(poster.info.pixelSize, CGSize(width: 320, height: 180), "海报缩小后仍显示视频原始尺寸")
        XCTAssertEqual(VideoPosterStore.shared.cachedInfo(for: url)?.pixelSize, poster.info.pixelSize)
        XCTAssertEqual(poster.info.duration, 2, accuracy: 0.5, "时长要来自文件本身")
        XCTAssertEqual(poster.info.durationText, "0:02")
        // The length is what a tile shows before the frame arrives, so it must be answerable on its own.
        let known = expectation(description: "info")
        var info: VideoPosterInfo?
        VideoPosterStore.shared.info(for: url) { info = $0; known.fulfill() }
        wait(for: [known], timeout: 15)
        XCTAssertEqual(info?.hasDuration, true)
    }

    @MainActor
    func testWallPersistsVideoDurationAndRejectsAnotherVersionWithoutReopeningMovie() throws {
        let dir = root.appendingPathComponent("films", isDirectory: true)
        let url = try makeVideo(in: dir, named: "persist.mp4", seconds: 7)
        let item = try XCTUnwrap(MediaEnumerator.scan(dir, volume: .network).first)
        let db = root.appendingPathComponent("tiles", isDirectory: true)
        let cache = ThumbnailCache(root: db)
        let wall = ThumbnailPipeline(maxPixelSize: 1536, diskCache: cache, upgradesThumbnails: true)
        wall.configureMediaDecoding(volume: .network, tier: .large)
        wall.reset(items: [item])
        wall.request(indices: [0])
        defer { wall.setPaused(true) }
        XCTAssertTrue(spin { wall.preview(at: 0) != nil })
        cache.flush()
        try fm.removeItem(at: url)
        let reopened = ThumbnailCache(root: db)
        var sourceReads = 0
        let info = VideoPosterStore(memoryBudget: 1024, disk: reopened) { _, _ in
            sourceReads += 1
            throw POSIXError(.EIO)
        }
        var first: VideoPosterInfo?
        info.info(for: url, stamp: item.version) { first = $0 }
        XCTAssertTrue(spin(seconds: 2) { first != nil })
        XCTAssertEqual(first?.durationText, "0:07")
        XCTAssertEqual(first?.pixelSize, CGSize(width: 320, height: 180))
        XCTAssertEqual(sourceReads, 0)
        let other = MediaVersion(size: item.size + 1, modified: item.modifiedInterval)
        var completed = false
        info.info(for: url, stamp: other) { value in XCTAssertNil(value); completed = true }
        XCTAssertTrue(spin(seconds: 2) { completed })
        XCTAssertEqual(sourceReads, 1)
        XCTAssertTrue(reopened.purgeSubtree(of: dir).succeeded)
        XCTAssertNil(reopened.videoInfo(path: url.browsingPath, stamp: item.version))
    }

    func testTransientVideoInfoFailureOrMissingDurationCanBeRetried() {
        let file = root.appendingPathComponent("retry.mov")
        let stamp = MediaVersion(size: 64, modified: 100)
        var count = 0
        let store = VideoPosterStore(memoryBudget: 1024) { _, _ in
            count += 1
            if count == 1 { throw POSIXError(.ETIMEDOUT) }
            return VideoPosterInfo(duration: count == 2 ? 0 : 23, pixelSize: CGSize(width: 320, height: 180))
        }
        var answers: [Double] = []
        for n in 1...3 {
            store.info(for: file, stamp: stamp) { answers.append($0?.duration ?? -1) }
            XCTAssertTrue(spin(seconds: 2) { answers.count == n })
        }
        XCTAssertEqual(answers, [-1, 0, 23])
        XCTAssertEqual(store.cachedInfo(for: file, stamp: stamp)?.duration, 23)
    }

    func testMovieSizeLimitHandlesRotationAndInvalidGeometry() {
        XCTAssertTrue(MediaLimits.acceptsVideo(CGSize(width: 8192, height: 4320)))
        XCTAssertTrue(MediaLimits.acceptsVideo(CGSize(width: 4320, height: 7680)))
        XCTAssertFalse(MediaLimits.acceptsVideo(CGSize(width: 8193, height: 100)))
        XCTAssertFalse(MediaLimits.acceptsVideo(CGSize(width: 4800, height: 4800)))
        for value: CGFloat in [0, .nan, .infinity, -.infinity, .greatestFiniteMagnitude] {
            XCTAssertFalse(MediaLimits.acceptsVideo(CGSize(width: value, height: 100)))
        }
    }

    func testForeignContainerIsRefusedInsteadOfDecoded() throws {
        // 一个真正的 mp4，只是名字换成 .mkv：容器类型由扩展名决定，系统打不开就不去打开。
        let source = try makeVideo(named: "source.mp4", seconds: 1)
        let renamed = root.appendingPathComponent("renamed.mkv")
        try FileManager.default.copyItem(at: source, to: renamed)
        XCTAssertThrowsError(try VideoPosterStore.shared.poster(for: renamed, maxPixelSize: 128)) { error in
            XCTAssertTrue(error is VideoPosterStore.UnsupportedContainer, "应当明确说系统解不了，而不是解码失败")
        }
        let refused = expectation(description: "info refused")
        VideoPosterStore.shared.info(for: renamed) { info in
            XCTAssertNil(info)
            refused.fulfill()
        }
        wait(for: [refused], timeout: 15)
    }

    func testGridWallDrawsRealFramesForVideos() throws {
        let folder = root.appendingPathComponent("Mixed", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try writeJPEG(folder.appendingPathComponent("photo.jpg"))
        try makeVideo(in: folder, named: "clip.mp4", seconds: 2)
        try Data("print(1)".utf8).write(to: folder.appendingPathComponent("script.py"))

        let browser = BrowserController()
        browser.window?.setContentSize(NSSize(width: 1200, height: 700))
        browser.open(folder)
        XCTAssertTrue(spin { !browser.session.isLoading && browser.session.items.count == 3 })
        browser.switchMode(.grid)
        browser.window?.contentView?.layoutSubtreeIfNeeded()

        let videoIndex = try XCTUnwrap(browser.session.items.firstIndex { $0.kind == .video })
        XCTAssertTrue(spin(seconds: 40) { browser.gridController.thumbnail(at: videoIndex) != nil },
                      "视频格子要拿到真实的一帧，而不是一个占位图标")
        let frame = try XCTUnwrap(browser.gridController.thumbnail(at: videoIndex))
        XCTAssertGreaterThan(frame.width, 8)
        XCTAssertFalse(browser.gridController.thumbnails.hasFailedForTesting(at: videoIndex))
    }

    func testListRowReportsTheLengthOfAVideo() throws {
        let folder = root.appendingPathComponent("List", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try makeVideo(in: folder, named: "clip.mp4", seconds: 65)

        let browser = BrowserController()
        browser.open(folder)
        XCTAssertTrue(spin { !browser.session.isLoading && browser.session.items.count == 1 })
        browser.switchMode(.list)
        let index = 0
        XCTAssertTrue(spin(seconds: 30) { browser.listController.thumbnail(at: index) != nil },
                      "列表行也要画真实的一帧")
        // 时长是异步补上的：行先显示，长度回来了再进第二行。
        let cell = try XCTUnwrap(browser.listController.table.view(atColumn: 0, row: index,
                                                                  makeIfNecessary: true) as? NSTableCellView)
        let detail = try XCTUnwrap(cell.subviews.compactMap { $0 as? NSTextField }
            .first { $0.font?.pointSize == 10.5 })
        XCTAssertTrue(spin(seconds: 20) { detail.stringValue.contains("1:05") },
                      "视频行应当写出长度（现在是「\(detail.stringValue)」）")
    }

    /// 同一行里的时长胶囊必须共用一条基线。
    ///
    /// 第一版把胶囊贴在**照片轮廓**的右下角，一行里宽高比不同的视频底边高低不一，时间就跟着乱飞
    /// （用户 2026-09-15 的截图：同一行 0:11 在上、0:18 在中、1:32 掉到最下）。现在贴的是**格子**
    /// 右下角，和文件夹名字贴格子底部是同一条约定。
    func testVideoDurationsShareOneBaselinePerRow() throws {
        let folder = root.appendingPathComponent("Videos", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try makeVideo(in: folder, named: "wide.mp4", seconds: 5, size: CGSize(width: 320, height: 180))
        try makeVideo(in: folder, named: "tall.mp4", seconds: 65, size: CGSize(width: 180, height: 320))
        try makeVideo(in: folder, named: "square.mp4", seconds: 605, size: CGSize(width: 240, height: 240))

        let browser = BrowserController()
        browser.window?.setContentSize(NSSize(width: 1200, height: 700))
        browser.open(folder)
        XCTAssertTrue(spin { !browser.session.isLoading && browser.session.items.count == 3 })
        browser.switchMode(.grid)
        browser.window?.contentView?.layoutSubtreeIfNeeded()

        let grid = browser.gridController
        XCTAssertTrue(spin(seconds: 30) {
            (0..<3).allSatisfy { !(grid.durationTextForTesting(at: $0) ?? "").isEmpty }
        }, "三格都应当显示出时长（现在是 \((0..<3).map { grid.durationTextForTesting(at: $0) ?? "-" })）")

        let frames = (0..<3).compactMap { grid.durationBadgeFrameForTesting(at: $0) }
        XCTAssertEqual(frames.count, 3, "三格都应当有胶囊")
        guard frames.count == 3 else { return }
        let bottoms = frames.map { $0.minY }
        for (index, frame) in frames.enumerated() {
            XCTAssertEqual(frame.minY, frames[0].minY, accuracy: 0.5,
                           "同一行的时长胶囊必须共用一条基线，不能跟着各张海报的底边跑（底边 \(bottoms)）")
            let cell = try XCTUnwrap(grid.collection.collectionViewLayout?
                .layoutAttributesForItem(at: IndexPath(item: index, section: 0))).frame
            XCTAssertEqual(frame.maxX, cell.maxX - 8, accuracy: 1,
                           "胶囊要贴**格子**的右边，不是照片轮廓的右边（格子右边 \(cell.maxX)，胶囊右边 \(frame.maxX)）")
        }
    }

    // MARK: - Inspector geometry and rows

    func testInspectorHeaderIsNotCoveredByTheToolbar() throws {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        window.setFrame(NSRect(x: 0, y: 0, width: 1436, height: 730), display: false)
        window.makeKeyAndOrderFront(nil)
        if browser.inspectorCollapsed { browser.toggleInspector() }
        window.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        window.layoutIfNeeded()

        let content = try XCTUnwrap(window.contentView)
        let safeTop = content.safeAreaInsets.top
        XCTAssertGreaterThan(safeTop, 20, "全尺寸内容视图应当为标题栏/工具栏留出安全区")

        let header = browser.inspector.headerForTesting
        let frame = header.convert(header.bounds, to: content)
        let topDown = content.bounds.height - frame.maxY
        XCTAssertGreaterThanOrEqual(topDown, safeTop - 0.5,
            "元数据面板顶部不能压在工具栏下面（顶部 \(topDown)，安全区 \(safeTop)）")

        // 面板本身仍然铺满整列：压到下面的是内容，不是面板背景。
        let panel = browser.inspector.convert(browser.inspector.bounds, to: content)
        XCTAssertLessThanOrEqual(content.bounds.height - panel.maxY, 0.5)
        window.orderOut(nil)
    }

    func testInspectorIsWidenedEnoughToReadMetadata() throws {
        let browser = BrowserController()
        let window = try XCTUnwrap(browser.window)
        window.setFrame(NSRect(x: 0, y: 0, width: 1436, height: 730), display: false)
        window.makeKeyAndOrderFront(nil)
        if browser.inspectorCollapsed { browser.toggleInspector() }
        // 展开动画结束后才会定宽度。
        RunLoop.current.run(until: Date().addingTimeInterval(1.0))
        window.layoutIfNeeded()
        XCTAssertGreaterThanOrEqual(browser.inspector.frame.width, InspectorView.preferredWidth - 1,
            "元数据面板要够宽，标签和值不能挤在一起")
        window.orderOut(nil)
    }

    func testWarningFromExifToolBecomesANoticeRowWithAChineseLabel() throws {
        let metadata = ExifMetadata(executable: "/opt/homebrew/bin/exiftool", version: "13.55",
            tags: [
                ExifTag(group: "ExifTool", name: "Warning", raw: "Unsupported file type"),
                ExifTag(group: "File", name: "FileName", raw: "网络"),
                ExifTag(group: "File", name: "ResourceForkSize", raw: "1391178"),
                ExifTag(group: "File", name: "FilePermissions", raw: "-rw-r--r--")
            ], invocation: "exiftool 网络")
        let sections = MetadataPresenter.sections(for: metadata)
        let notices = try XCTUnwrap(sections.first { $0.title == "提示" },
                                    "exiftool 的 Warning 应当单独成组，而不是混在几百个标签里")
        XCTAssertEqual(notices.rows.first?.label, "警告")
        XCTAssertEqual(notices.rows.first?.value, "Unsupported file type")
        XCTAssertTrue(notices.rows.first?.isNotice == true)
        XCTAssertEqual(sections.first?.title, "提示", "提示排在最前面")
        XCTAssertTrue(sections.allSatisfy { !$0.symbol.isEmpty }, "每个分组都要有图标")
        XCTAssertTrue(sections.allSatisfy { !$0.rows.isEmpty })

        let rows = sections.flatMap(\.rows)
        XCTAssertEqual(rows.first { $0.tagName == "ResourceForkSize" }?.label, "资源分支")
        XCTAssertEqual(rows.first { $0.tagName == "FilePermissions" }?.value, "-rw-r--r--",
                       "符号形式的权限原样保留，数字形式才需要翻译")
    }

    func testNumericPermissionsAreTranslated() throws {
        XCTAssertEqual(MetadataPresenter.hint(forTag: "ResourceForkSize"), "资源分支")
        XCTAssertEqual(MetadataPresenter.hint(forTag: "Warning"), "警告")
        let metadata = ExifMetadata(executable: "exiftool", version: nil,
            tags: [ExifTag(group: "File", name: "FilePermissions", raw: "100644")],
            invocation: "")
        let value = MetadataPresenter.sections(for: metadata).flatMap(\.rows)
            .first { $0.tagName == "FilePermissions" }?.value
        XCTAssertEqual(value, "rw-r--r--", "100644 要翻成 rw-r--r--，不能把模式位原样丢给用户")
    }
}

extension MediaDisplayTests {
    @MainActor
    private func displayedTile(_ index: Int, in plane: GridPinchPreview) throws -> CALayer {
        let box = try XCTUnwrap(plane.displayedFrame(at: index))
        let shown = try XCTUnwrap(plane.layer.presentation())
        let slot = try XCTUnwrap(shown.sublayers?.first {
            abs($0.frame.midX + shown.frame.minX - box.midX) < 1 &&
            abs($0.frame.midY + shown.frame.minY - box.midY) < 1
        })
        let content = try XCTUnwrap(slot.sublayers?.first)
        XCTAssertEqual(content.frame, slot.bounds)
        return content
    }

    /// Check actual drawing in the middle of the photo area. A solid grey
    /// rounded rectangle with a perfectly valid frame must fail this test.
    @MainActor
    private func iconContrast(in tile: CALayer) throws -> Int {
        let side = 96
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        try pixels.withUnsafeMutableBytes { raw in
            let cg = try XCTUnwrap(CGContext(data: raw.baseAddress, width: side, height: side,
                bitsPerComponent: 8, bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            cg.scaleBy(x: CGFloat(side) / tile.bounds.width, y: CGFloat(side) / tile.bounds.height)
            tile.render(in: cg)
        }
        var low = 255, high = 0
        for y in 21..<75 {
            for x in 21..<75 {
                let alpha = Int(pixels[(y * side + x) * 4 + 3])
                low = min(low, alpha)
                high = max(high, alpha)
            }
        }
        return high - low
    }

    @MainActor
    func testPinchKeepsSystemIconsSymbolsAndTypeLabelsWithFilenamesHidden() throws {
        let folder = root.appendingPathComponent("Mixed", isDirectory: true)
        try fm.createDirectory(at: folder.appendingPathComponent("Empty"), withIntermediateDirectories: true)
        for name in ["01.wav", "02.txt", "03.mkv", "04.jpg", "05.arw", "06", "07.aiff"] {
            try Data([1,2,3]).write(to: folder.appendingPathComponent(name))
        }
        let b = BrowserController()
        let w = try XCTUnwrap(b.window)
        w.setFrame(NSRect(x: 40, y: 70, width: 1110, height: 730), display: false)
        w.makeKeyAndOrderFront(nil)
        defer { w.orderOut(nil) }
        b.open(folder)
        let g = b.gridController
        XCTAssertTrue(spin { !b.scanning && b.session.items.count == 8 })
        g.setShowsFilenames(false)
        let cv = g.collection
        let clip = try XCTUnwrap(cv.enclosingScrollView?.contentView)
        let viewport = clip.bounds
        let sequence = b.session.items
        let audio = try XCTUnwrap(sequence.firstIndex { $0.name == "01.wav" })
        b.session.select(index: audio)
        let event = SampleGesture()
        event.kind = .magnify
        event.point = g.view.convert(CGPoint(x: 410, y: 245), to: nil)
        let loads = g.fullReloadCountForTesting
        event.stagePhase = .began
        event.scale = -0.42
        w.sendEvent(event)
        let plane = try XCTUnwrap(g.pinch.preview)
        XCTAssertTrue(spin { plane.isReady && cv.layer?.presentation()?.opacity == 0 })
        for (i,item) in sequence.enumerated() {
            let tile = try displayedTile(i, in: plane)
            XCTAssertGreaterThan(try iconContrast(in: tile), 45, "\(item.name) 不能只剩灰块")
            let words = tile.sublayers?.compactMap { ($0 as? CATextLayer)?.string as? String } ?? []
            if let kind = MediaIcon.badgeText(for: item) {
                XCTAssertTrue(words.contains(kind), "隐藏文件名仍需显示 \(kind)")
            }
            if !item.isDirectory { XCTAssertFalse(words.contains(item.name)) }
        }
        event.stagePhase = .changed
        event.scale = -0.39
        w.sendEvent(event)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(plane.arrangement, .nine)
        XCTAssertGreaterThan(try iconContrast(in: displayedTile(audio, in: plane)), 45)
        XCTAssertEqual(g.fullReloadCountForTesting, loads)
        XCTAssertEqual(clip.bounds, viewport)
        event.stagePhase = .cancelled
        event.scale = 0
        w.sendEvent(event)
        XCTAssertTrue(spin { !g.pinch.isSettling })
        XCTAssertEqual(g.zoom, .five)
        XCTAssertEqual(g.fullReloadCountForTesting, loads)
        XCTAssertEqual(cv.layer?.opacity, 1)
        XCTAssertNil(plane.layer.superlayer)
        XCTAssertEqual(b.session.selection, [audio])
        XCTAssertEqual(b.session.items, sequence)
    }
}

extension MediaDisplayTests {
    @MainActor
    func testPinchRetainsVideoDurationLiveMarkerAndFolderContrast() throws {
        let directory = root.appendingPathComponent("Artwork", isDirectory: true)
        let album = directory.appendingPathComponent("Album", isDirectory: true)
        try fm.createDirectory(at: album, withIntermediateDirectories: true)
        try writeJPEG(album.appendingPathComponent("cover.jpg"))
        let still = try writeJPEG(directory.appendingPathComponent("Still.jpg"), width: 480, height: 320)
        let movie = try makeVideo(in: directory, named: "Movie.mov", seconds: 2)
        let b = BrowserController()
        let w = try XCTUnwrap(b.window)
        w.setFrame(NSRect(x: 40, y: 70, width: 1260, height: 800), display: false)
        w.makeKeyAndOrderFront(nil)
        defer { w.orderOut(nil) }
        b.open(directory)
        let g = b.gridController
        XCTAssertTrue(spin { !b.scanning && b.session.items.count == 3 })
        let video = try XCTUnwrap(b.session.items.firstIndex { $0.url == movie })
        let photo = try XCTUnwrap(b.session.items.firstIndex { $0.url == still })
        let folder = try XCTUnwrap(b.session.items.firstIndex { $0.isDirectory })
        XCTAssertTrue(spin(seconds: 8) {
            g.durationTextForTesting(at: video) == "0:02" && g.folderPreviewForTesting(at: folder) != nil &&
                g.thumbnail(at: video) != nil && g.thumbnail(at: photo) != nil
        })
        for i in [video, photo] {
            b.session.mergeMetadata(PhotoMetadata(liveID: "pair"), for: b.session.items[i])
        }
        let e = SampleGesture()
        e.kind = .magnify
        e.point = g.view.convert(NSPoint(x: 100, y: 200), to: nil)
        let demand = g.thumbnails.wantedIndicesForTesting
        for style in [GridStyle.fit, .square] {
            g.setStyle(style)
            e.stagePhase = .began
            e.scale = -0.4
            w.sendEvent(e)
            let plane = try XCTUnwrap(g.pinch.preview)
            XCTAssertTrue(spin { plane.layer.presentation()?.sublayers?.count == 3 })
            for i in [video, photo] {
                let tile = try displayedTile(i, in: plane)
                let children = try XCTUnwrap(tile.sublayers)
                let picture = try XCTUnwrap(children.first)
                let badge = try XCTUnwrap(children.first { $0.contents != nil && $0.bounds.width == 20 })
                XCTAssertTrue(picture.frame.contains(badge.frame), "实况标记需要落在可见照片中")
                XCTAssertEqual(badge.frame.minX - picture.frame.minX, picture.frame.maxY - badge.frame.maxY, accuracy: 1)
                if i == video {
                    let duration = try XCTUnwrap(children.first { $0.anchorPoint == CGPoint(x: 1, y: 0) })
                    XCTAssertNotNil(duration.contents)
                    XCTAssertEqual(duration.frame.maxX, tile.bounds.maxX - 8, accuracy: 1)
                    XCTAssertEqual(duration.frame.minY, 10, accuracy: 1)
                }
            }
            let cover = try displayedTile(folder, in: plane)
            let name = try XCTUnwrap(cover.sublayers?.compactMap { $0 as? CATextLayer }.first)
            XCTAssertEqual(name.string as? String, "Album")
            XCTAssertEqual(name.foregroundColor, NSColor.white.cgColor)
            XCTAssertTrue(cover.sublayers?.first?.sublayers?.contains { $0 is CAGradientLayer } == true)
            e.stagePhase = .cancelled
            e.scale = 0
            w.sendEvent(e)
            XCTAssertTrue(spin { !g.pinch.isSettling })
            XCTAssertNil(plane.layer.superlayer)
            XCTAssertEqual(g.durationTextForTesting(at: video), "0:02")
            XCTAssertEqual(g.thumbnails.wantedIndicesForTesting, demand)
        }
    }
}

extension MediaDisplayTests {
    @MainActor
    func testPinchBorrowsOnlyTheCurrentVersionOfDisplayedArtwork() throws {
        let url = library.appendingPathComponent("Photo1.jpg")
        func item(_ id: UInt64) -> MediaItem {
            MediaItem(url: url, name: url.lastPathComponent, kind: .image, isDirectory: false,
                      size: 64, modified: .distantPast, created: .distantPast, fileID: id)
        }
        let cell = MediaGridItem()
        cell.loadView()
        cell.view.frame = CGRect(x: 0, y: 0, width: 150, height: 172)
        cell.applyMetrics(.seven, style: .fit, photoArea: 150)
        let image = try PreviewDecoder.decode(url: url, maxPixelSize: 160).image
        cell.configure(item: item(1), thumbnail: image)
        XCTAssertTrue(cell.displayedContent(for: item(1))?.image === image)
        XCTAssertNil(cell.displayedContent(for: item(2)), "路径相同的替换文件不能借旧图")
        cell.configure(item: item(2), thumbnail: nil)
        XCTAssertNil(cell.displayedContent(for: item(1)))
        XCTAssertNil(cell.displayedContent(for: item(2))?.image)
    }
}
