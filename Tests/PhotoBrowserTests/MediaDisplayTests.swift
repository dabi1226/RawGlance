import XCTest
import AppKit
import AVFoundation
@testable import PhotoBrowser
@testable import PhotoBrowserCore

/// What the window shows for a file that is not a plain photo: video frames and lengths, the
/// system's icon and the extension for everything else — plus the inspector's geometry, which the
/// transparent toolbar used to cover.
final class MediaDisplayTests: WallTestCase {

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
        if window.isKeyWindow {
            cell.view.effectiveAppearance.performAsCurrentDrawingAppearance {
                XCTAssertEqual(cell.selectionBorderColorForTesting, NSColor.selectedContentBackgroundColor.cgColor)
                XCTAssertEqual(cell.fileCaptionColorForTesting, NSColor.controlAccentColor.cgColor)
            }
        }
        XCTAssertTrue(window.makeFirstResponder(nil))
        cell.view.effectiveAppearance.performAsCurrentDrawingAppearance {
            XCTAssertEqual(cell.selectionBorderColorForTesting, NSColor.unemphasizedSelectedContentBackgroundColor.cgColor)
            XCTAssertEqual(cell.fileCaptionColorForTesting, NSColor.labelColor.cgColor)
        }
        XCTAssertEqual(cell.photoFrameInCollection, frame)
        XCTAssertEqual(grid.collection.visibleRect.origin, offset)
        XCTAssertEqual(browser.session.selection, IndexSet(integer: index))
        browser.session.clearSelection()
        XCTAssertEqual(cell.selectionBorderWidthForTesting, 0)
        cell.view.effectiveAppearance.performAsCurrentDrawingAppearance {
            XCTAssertEqual(cell.fileCaptionColorForTesting, NSColor.secondaryLabelColor.cgColor)
        }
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

    func testTilesSayWhatAnUnknownFileIs() {
        let script = MediaItem(url: URL(fileURLWithPath: "/tmp/clean.py"), name: "clean.py", kind: .other,
                               isDirectory: false, size: 1, modified: Date(), created: Date(), fileID: 0)
        XCTAssertEqual(MediaIcon.badgeText(for: script), "PY", "没有画面可画的格子必须说出它是什么")
        XCTAssertNotNil(MediaIcon.documentIcon(for: script), "其他类型用系统图标，不用一个通用照片符号")
        XCTAssertTrue(MediaIcon.prefersDocumentIcon(for: script))
        XCTAssertTrue(MediaIcon.toolTip(for: script).contains("默认应用"))

        let noExtension = MediaItem(url: URL(fileURLWithPath: "/tmp/网络"), name: "网络", kind: .other,
                                    isDirectory: false, size: 1, modified: Date(), created: Date(), fileID: 0)
        XCTAssertEqual(MediaIcon.badgeText(for: noExtension), "文件")

        let photo = MediaItem(url: URL(fileURLWithPath: "/tmp/a.jpg"), name: "a.jpg", kind: .image,
                              isDirectory: false, size: 1, modified: Date(), created: Date(), fileID: 0)
        XCTAssertNil(MediaIcon.badgeText(for: photo), "照片画它自己，不挂标签")
        XCTAssertNil(MediaIcon.documentIcon(for: photo))
        XCTAssertEqual(MediaIcon.toolTip(for: photo), photo.name, "应用内打开照片时不提示外部应用")
        let folder = MediaItem(url: URL(fileURLWithPath: "/tmp/shoot", isDirectory: true), name: "shoot",
                               kind: .other, isDirectory: true, size: 0, modified: Date(), created: Date(), fileID: 0)
        XCTAssertTrue(MediaIcon.toolTip(for: folder).contains("打开文件夹"))

        let foreignVideo = MediaItem(url: URL(fileURLWithPath: "/tmp/a.mkv"), name: "a.mkv", kind: .video,
                                     isDirectory: false, size: 1, modified: Date(), created: Date(), fileID: 0)
        XCTAssertEqual(MediaIcon.badgeText(for: foreignVideo), "MKV", "播不了的视频要标出容器类型")
        XCTAssertTrue(MediaIcon.toolTip(for: foreignVideo).contains("无法直接播放"))

        let playableVideo = MediaItem(url: URL(fileURLWithPath: "/tmp/a.mp4"), name: "a.mp4", kind: .video,
                                      isDirectory: false, size: 1, modified: Date(), created: Date(), fileID: 0)
        XCTAssertNil(MediaIcon.badgeText(for: playableVideo), "能播的视频画画面和时长")
        XCTAssertEqual(MediaIcon.toolTip(for: playableVideo), playableVideo.name)
    }

    // MARK: - Video posters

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
        XCTAssertEqual(poster.info.duration, 2, accuracy: 0.5, "时长要来自文件本身")
        XCTAssertEqual(poster.info.durationText, "0:02")
        // The length is what a tile shows before the frame arrives, so it must be answerable on its own.
        let known = expectation(description: "info")
        var info: VideoPosterInfo?
        VideoPosterStore.shared.info(for: url) { info = $0; known.fulfill() }
        wait(for: [known], timeout: 15)
        XCTAssertEqual(info?.hasDuration, true)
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

    // MARK: - Fixtures

    /// A real, tiny H.264 clip: the video paths must be exercised against a file AVFoundation can
    /// actually open, not a stub with the right extension.
    @discardableResult
    private func makeVideo(in folder: URL? = nil, named name: String, seconds: Int,
                           size: CGSize = CGSize(width: 320, height: 180)) throws -> URL {
        let directory = folder ?? root!
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: name.hasSuffix(".mp4") ? .mp4 : .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height)
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
            sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
                                          kCVPixelBufferWidthKey as String: Int(size.width),
                                          kCVPixelBufferHeightKey as String: Int(size.height)])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let frames = seconds * 12
        for frame in 0..<frames {
            XCTAssertTrue(spin { input.isReadyForMoreMediaData })
            var buffer: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(adaptor.pixelBufferPool), &buffer),
                           kCVReturnSuccess)
            let pixels = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            // 每一帧颜色不同，这样"取到的是哪一帧"也能看出来。
            memset(CVPixelBufferGetBaseAddress(pixels), Int32(40 + frame * 200 / max(1, frames)),
                   CVPixelBufferGetDataSize(pixels))
            CVPixelBufferUnlockBaseAddress(pixels, [])
            XCTAssertTrue(adaptor.append(pixels, withPresentationTime: CMTime(value: Int64(frame), timescale: 12)))
        }
        input.markAsFinished()
        let done = expectation(description: "video fixture encoded")
        writer.finishWriting { done.fulfill() }
        wait(for: [done], timeout: 30)
        XCTAssertEqual(writer.status, .completed)
        return url
    }
}
